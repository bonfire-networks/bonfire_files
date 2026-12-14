# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Fasp do
  @moduledoc """
  Which FASP stores a media: the media side of the FASP glue. The FASP side (the peers, their order, the cache of calls to them) is `Bonfire.Fasp.Client` in bonfire_fasp, reached through `Bonfire.Common.Utils.maybe_apply/3`, so there is no provider when bonfire_fasp is off or absent.
  """

  alias Bonfire.Common.Utils
  require Untangle

  @capability "rms"

  @doc """
  The FASP that stores a media of `content_type` (its stored row, a `Bonfire.Fasp.Client.PeerProvider`, whose `id` is the AP Peer's id), or `nil`: the first of the FASPs with `rms` enabled, in the admin's order, whose `features` list the type. A FASP whose `features` can't be read (the call failed, or it lists no content types) counts as accepting any type, in its place; one whose list leaves the type out is skipped. The exception is a failure by 401: the FASP has no record of this instance (eg. it lost our registration), so it is skipped, and it is marked as such (`Bonfire.Fasp.Client.mark_unrecognised/1`), which also takes it out of the list of FASPs with `rms`. Limitation: only the answer 401 skips a FASP, a timeout or any other status still counts as "accepts any type". With none the media is stored on this instance.

  The `features` of a FASP are cached (`Bonfire.Fasp.Client.cached_capability_call/3`).
  """
  def provider_for(content_type) when is_binary(content_type) do
    @capability
    |> peers()
    |> Enum.find(&accepts?(&1, content_type))
  end

  @doc """
  The URL at which the provider serves the media of a hold (given as the hold, or the id of its locator, `locator_id/1`), signed by us (`Fasp.Media.PublicUrl.build/4`), or `nil`: no hold has that id, its media has no extension listed for its type (`Bonfire.Files.MimeTypes.canonical_extension/1`), the provider is gone, or its namespace can't be had.

  The extension is the media's own, so the provider keeps its type. The namespace is asked once per provider and hour (`Bonfire.Fasp.Client.cached_capability_call/3`), the signature is computed here.

  Limits: it does not check the hold's `status`, a caller that has none (`Bonfire.Files.FaspStorage`, which is given only a locator's id) leaves that to whoever set the locator; the provider is not asked whether it still has the file; an id that is only a `request_id` (no Peer id before it) gives `nil`, as there is no telling which provider it is of. Alternative: `check_hold/1` for the status.
  """
  def public_url(locator_id) when is_binary(locator_id) do
    import Ecto.Query

    with [peer_id, request_id] <- String.split(locator_id, "/", parts: 2),
         %Bonfire.Files.Hold{} = hold <-
           Bonfire.Common.Config.repo().one(
             from(h in Bonfire.Files.Hold,
               where: h.peer_id == ^peer_id and h.request_id == ^request_id,
               limit: 1
             )
           ) do
      public_url(hold)
    else
      _ -> nil
    end
  end

  def public_url(%Bonfire.Files.Hold{} = hold) do
    with {:ok, %Bonfire.Files.Media{media_type: media_type}} <-
           Bonfire.Files.Media.one(id: hold.id),
         ext when is_binary(ext) <- Bonfire.Files.MimeTypes.canonical_extension(media_type),
         %{} = row <-
           Utils.maybe_apply(Bonfire.Fasp.Peer, :get, [hold.peer_id, :client],
             fallback_return: nil
           ),
         namespace when is_binary(namespace) <-
           Utils.maybe_apply(
             Bonfire.Fasp.Client,
             :cached_capability_call,
             [row, :namespace, &Fasp.Media.Client.namespace/1],
             fallback_return: nil
           ),
         %{} = peer <- Utils.maybe_apply(Bonfire.Fasp.Peer, :to_fasp, [row], fallback_return: nil) do
      Utils.maybe_apply(Fasp.Media.PublicUrl, :build, [peer, namespace, hold.request_id, ext],
        fallback_return: nil,
        no_argument_rescue: true
      )
    else
      _ -> nil
    end
  end

  @doc """
  Reads the provider's status of a `hold` and saves it: the on-demand check (there is no poll job; the provider's webhooks, `receive_hook/2`, set the status without a call).

  - `:ok` and `:rejected` are final: the hold is returned as it is, with no call.
  - `:enqueued`: asks the provider once (`Fasp.Media.Client.media/2`, not cached here, the caller's cache is the debounce). The answer `:ok` makes the hold `:ok`; `:rejected` makes it `:rejected`, with the reason's `code` as `reason_code`; `:enqueued`, `:processing` or a status we don't know (a warning is logged) leave it `:enqueued`.
  - A call that fails (an error, an unsigned answer, a timeout, a peer that is gone) writes nothing and returns the hold.

  Returns `{:ok, hold}` with the hold as it is now. Limits: a final status is never checked again, so a file the provider later loses stays `:ok`; the 401 of a provider that lost our registration is not marked here (`Bonfire.Fasp.Client.cached_capability_call/3` marks it, this call is not wrapped in it); two checks at the same moment can both call the provider. Alternative: a background job per hold, not built.
  """
  def check_hold(%Bonfire.Files.Hold{status: :enqueued} = hold) do
    with %{} = row <-
           Utils.maybe_apply(Bonfire.Fasp.Peer, :get, [hold.peer_id, :client],
             fallback_return: nil
           ),
         %{} = peer <- Utils.maybe_apply(Bonfire.Fasp.Peer, :to_fasp, [row], fallback_return: nil),
         {:ok, %{status: status} = answer} <-
           Utils.maybe_apply(Fasp.Media.Client, :media, [peer, hold.request_id],
             fallback_return: {:error, :no_media_provider},
             no_argument_rescue: true
           ) do
      apply_status(hold, status, answer)
    else
      error ->
        Untangle.warn(error, "Could not check the provider's status of hold #{hold.request_id}")
        {:ok, hold}
    end
  end

  # an `:ok` hold whose row has no file yet (eg. a status set by something that has no row to update) gets it now
  def check_hold(%Bonfire.Files.Hold{status: :ok} = hold) do
    put_file(hold)
    {:ok, hold}
  end

  def check_hold(%Bonfire.Files.Hold{} = hold), do: {:ok, hold}

  @doc """
  Applies a webhook the provider `peer` (the verified `Fasp.Peer` that sent it) posted to us, given as its raw JSON `body`: the push counterpart of `check_hold/1`.

  The body's `hook` decides, not the URL it came to. The hold is found by the peer's id and the payload's `id` (the hold's `request_id`; an integer is read as its string), so a provider can only change its own holds. When that hold is `:enqueued`, `create` makes it `:ok` and gives its media the locator file, and `reject` makes it `:rejected` with the reason's `code` and applies the fallback, exactly as `check_hold/1` does for those answers; the provider is not called.

  Returns `:ok` for every well-formed hook, including one for a hold we don't have (eg. its media was deleted), a hold that is already final (left as it is), a `delete` hook (not acted on, logged: a hold whose file the provider removed stays as it is) and an unknown hook (logged), as the provider rolls its store back on any other answer. Returns `{:error, :invalid}` for a body that is not a JSON object with a `hook` and a `data` object that has an `id`.

  Limits: a `create` or `reject` for a hold that is `:ok` or `:rejected` is ignored, so a provider can't change a final status (nor correct a wrong one); the payload's `status` is not read, the hook's name is; two hooks at the same moment for one hold can both apply. Alternative: `check_hold/1` asks the provider for the status.
  """
  def receive_hook(peer, body) when is_binary(body) do
    with {:ok, %{} = json} <- Jason.decode(body),
         {:ok, hook, %{id: request_id} = media} when is_binary(request_id) <-
           Utils.maybe_apply(Fasp.Media.Client, :parse_hook, [peer, json],
             fallback_return: {:error, :invalid_response},
             no_argument_rescue: true
           ) do
      apply_hook(hook, peer, media)
    else
      _ -> {:error, :invalid}
    end
  end

  def receive_hook(_peer, _body), do: {:error, :invalid}

  defp apply_hook(hook, peer, %{id: request_id} = media) when hook in [:create, :reject] do
    case held_by_request(peer.local_id, request_id) do
      %Bonfire.Files.Hold{status: :enqueued} = hold ->
        apply_status(hold, if(hook == :create, do: :ok, else: :rejected), media)

      _ ->
        :noop
    end

    :ok
  end

  defp apply_hook(:delete, peer, %{id: request_id}) do
    Untangle.info(
      "The provider #{inspect(peer.base_url)} sent a delete hook for #{inspect(request_id)}: not acted on"
    )

    :ok
  end

  defp apply_hook(hook, peer, %{id: request_id}) do
    Untangle.warn(
      "The provider #{inspect(peer.base_url)} sent an unknown hook #{inspect(hook)} for #{inspect(request_id)}"
    )

    :ok
  end

  defp held_by_request(peer_id, request_id) do
    import Ecto.Query

    Bonfire.Common.Config.repo().one(
      from(h in Bonfire.Files.Hold,
        where: h.peer_id == ^peer_id and h.request_id == ^request_id,
        limit: 1
      )
    )
  end

  @doc "The hold of a media (the one found first when a provider held it twice, which is not designed), or `nil`. Limits: a media a provider holds twice answers for one of them only."
  def hold_for(media_id) when is_binary(media_id) do
    import Ecto.Query

    Bonfire.Common.Config.repo().one(
      from(h in Bonfire.Files.Hold, where: h.id == ^media_id, order_by: h.peer_id, limit: 1)
    )
  end

  defp apply_status(hold, :ok, _answer) do
    with {:ok, %{status: :ok} = ok} <- update_hold(hold, %{status: :ok}) do
      put_file(ok)
      {:ok, ok}
    else
      _ -> {:ok, hold}
    end
  end

  defp apply_status(hold, :rejected, answer) do
    with {:ok, rejected} <-
           update_hold(hold, %{status: :rejected, reason_code: answer[:reason][:code]}),
         true <- rejected.status == :rejected do
      fall_back(rejected)
      {:ok, rejected}
    else
      _ -> {:ok, hold}
    end
  end

  defp apply_status(hold, status, _answer) when status in [:enqueued, :processing],
    do: {:ok, hold}

  defp apply_status(hold, status, _answer) do
    Untangle.warn(status, "The provider sent an unknown status for hold #{hold.request_id}")
    {:ok, hold}
  end

  @doc """
  The `id` of the locator of a `hold`'s file (see `Bonfire.Files.FaspStorage`): `<Peer id>/<request_id>`, so the provider is known from the id alone, and a `request_id` that two providers issue is not confused.

  Limits: a locator whose id is only the `request_id` is not supported (none was ever stored); a `request_id` must not make the id longer than the locator's column allows.
  """
  def locator_id(%Bonfire.Files.Hold{peer_id: peer_id, request_id: request_id}),
    do: "#{peer_id}/#{request_id}"

  # the provider holds the file: the row's `file` becomes a locator for `Bonfire.Files.FaspStorage` (its `id` the hold's `locator_id/1`), so pages see a file and show it. A row that already has a file keeps it (a file is never stored both here and at a provider)
  defp put_file(%{id: media_id} = hold) do
    with {:ok, %Bonfire.Files.Media{file: nil} = media} <- Bonfire.Files.Media.one(id: media_id),
         {:ok, _} <-
           media
           |> Ecto.Changeset.cast(
             %{
               # TODO: optimise: the id repeats the Peer id the hold already has (the hold is found by it and the request id), so a smaller id (or a lookup by the media's id) would do
               file: %{storage: to_string(Bonfire.Files.FaspStorage), id: locator_id(hold)},
               # a row of a stored file names its definition, which `Bonfire.Common.Media.media_url/1` reads to find the file's URL (a link to a remote file has none, and gives its origin)
               metadata: put_module(media)
             },
             [:file, :metadata]
           )
           |> Bonfire.Common.Config.repo().update() do
      # the redirect's lookup of this media may hold the origin's URL
      Bonfire.Common.Cache.remove("redir_lookup:#{media_id}")
    end
  end

  defp put_module(%{metadata: metadata, media_type: media_type}) do
    case Bonfire.Files.definition_module(nil, %{media_type: media_type}) do
      module when is_atom(module) and not is_nil(module) ->
        Map.put_new(metadata || %{}, "module", to_string(module))

      _ ->
        metadata || %{}
    end
  end

  # once, at the change to rejected: the kind's knob says whether the file is stored here (`:local_cache`) or stays a link (`:origin`)
  defp fall_back(%{id: media_id}) do
    with {:ok, %Bonfire.Files.Media{file: nil} = media} <- Bonfire.Files.Media.one(id: media_id),
         :local_cache <- Bonfire.Files.RemoteMediaPresets.fallback(media) do
      Bonfire.Files.RemoteMedia.queue_local(media)
    end
  end

  defp update_hold(hold, attrs) do
    case hold |> Bonfire.Files.Hold.changeset(attrs) |> Bonfire.Common.Config.repo().update() do
      {:ok, hold} ->
        {:ok, hold}

      error ->
        Untangle.error(error, "Could not save the status of hold #{hold.request_id}")
        {:ok, hold}
    end
  end

  defp peers(capability) do
    case Utils.maybe_apply(Bonfire.Fasp.Client, :peers_with_capability, [capability],
           fallback_return: []
         ) do
      peers when is_list(peers) -> peers
      _ -> []
    end
  end

  @doc """
  Whether some FASP with `rms` enabled could store media of a kind (`:image`, `:video`, `:audio` or `:document`, as `Bonfire.Files.RemoteMediaPresets.kind/1` gives): one of them lists a content type of that kind, or lists none, or its `features` can't be read. A FASP that answers 401 to `features` (it does not know this instance, see `provider_for/1`) does not count.

  This is only a first answer, per kind: a FASP listing `image/png` makes it true for `:image` although it would refuse `image/webp`. Use `provider_for/1` with the media's content type to know which FASP stores one media.

  It reads the cached `features` of each FASP in turn, so it makes one request per FASP when the cache is empty.
  """
  def supports_kind?(kind) do
    @capability
    |> peers()
    |> Enum.any?(fn peer ->
      case listed_types(peer) do
        :any ->
          true

        :unrecognised ->
          false

        types ->
          Enum.any?(types, &(Bonfire.Files.RemoteMediaPresets.kind(%{media_type: &1}) == kind))
      end
    end)
  end

  defp accepts?(peer, content_type) do
    case listed_types(peer) do
      :any -> true
      :unrecognised -> false
      types -> content_type in types
    end
  end

  defp listed_types(peer) do
    case Utils.maybe_apply(
           Bonfire.Fasp.Client,
           :cached_capability_call,
           [peer, :features, &Fasp.Media.Client.features/1],
           fallback_return: nil
         ) do
      %{content_types: [_ | _] = types} -> types
      nil -> if unrecognised?(peer), do: :unrecognised, else: :any
      _ -> :any
    end
  end

  # the cached call marks a peer that answered 401, and gives nil as for any failed call
  defp unrecognised?(peer),
    do:
      Utils.maybe_apply(Bonfire.Fasp.Client, :unrecognised?, [peer], fallback_return: false) ==
        true
end
