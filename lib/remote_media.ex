defmodule Bonfire.Files.RemoteMedia do
  @moduledoc """
  The local cache of remote media: the files of remote attachments are stored here instead of being linked to at their origin, where `Bonfire.Files.RemoteMediaPresets` says so.

  An incoming attachment first becomes a row that links to its origin (as always); `queue/2` then queues one job for each such row that the presets keep here, which stores the file on that same row (see `Bonfire.Files.RemoteMediaWorker`). Until it is stored, such a row is pending (see `mark_pending/2`): a page shows a link to its origin instead of loading it.
  """
  alias Bonfire.Files
  alias Bonfire.Files.Media
  alias Bonfire.Files.RemoteMediaPresets
  alias Bonfire.Files.RemoteMediaWorker

  # the key a row carries, in memory only, when a page is to show it as a link
  @pending_key "remote_media_pending"
  # set with it when a media provider is to store the row (`:fasp_cache`), so a page links to our `/files/redir` URL for it without asking the presets again
  @provider_key "remote_media_pending_provider"

  # kept in a row's metadata when whoever saved it chose that its file stays at its origin (eg. an import whose "download images" box was left unticked)
  @stays_link_key "remote_media_stays_link"

  @doc "The metadata key a row carries (set to `true`, saved with the row) when whoever saved it chose to keep it as a link to its origin: `mark_pending/2` leaves such a row alone, so a page loads the file from its origin whatever the presets say. Limit: it stops only the marking of a page, not `queue/2` or `queue_local/2`, which the caller doesn't call for such a row."
  def stays_link_key, do: @stays_link_key

  # rows of an older id than this instance's cutoff were made before the presets existed, and nothing queued a job for them
  @cutoff_key :remote_media_presets_since

  @doc "Queues a job for each Media row in `uploaded_media` (a row, or a list of them, possibly nested and holding `nil`) that is a link to a remote file with nothing stored, whose media type has a definition (a link preview has none), and that the presets keep here in the given `:scope` (`:direct`, `:non_public` or `:public`; without one, or with an unknown one, nothing is queued).

  With the `:user_id` option, each job carries it as `user_id` in its args: the local user the file is for, so the job shows on that user's own status page. The worker ignores it.

  A row that the presets give to a media provider (`:fasp_cache`) gets no local job: no file is stored here for it. With the `:ap_id` option (the AP id of the post), one job per provider is queued instead, with args `peer_id` (the AP Peer's id of the provider, the `id` of its stored row), `ap_id` and `media_ids` (every row of this call that provider takes and does not hold yet). Limits: without `:ap_id` such rows get no job, and the provider's answer, and the fallback when it fails, are for the job to handle (`Bonfire.Files.RemoteMediaWorker`)."
  def queue(uploaded_media, opts \\ []) do
    scope = opts[:scope]

    rows =
      uploaded_media
      |> List.wrap()
      |> List.flatten()
      |> Enum.filter(&needs_file?/1)
      |> Enum.group_by(&RemoteMediaPresets.decision(scope, &1))

    local = Enum.map(rows[:local_cache] || [], &insert_job(job_args(&1, opts)))
    local ++ queue_provider_rows(rows[:fasp_cache] || [], opts)
  end

  @doc "Queues the local job (`Bonfire.Files.RemoteMediaWorker`) that stores the file of one row here, whatever the presets say, and returns the inserted job. For a row a provider did not keep (`Bonfire.Files.Fasp.check_hold/1`, after a rejection): `queue/2` would send such a row back to the provider, since the presets still give it to one. It checks nothing: the row's fallback knob (`RemoteMediaPresets.fallback/1`) and whether it needs a file are for the caller; the worker stores nothing for a row that is not a link to a remote file. Alternative: `queue/2` for rows the presets keep here."
  def queue_local(%Media{} = media, opts \\ []), do: insert_job(job_args(media, opts))

  # one job per provider, for the rows of the post that it takes and does not hold yet. No file is stored here for them
  defp queue_provider_rows(rows, opts) do
    case opts[:ap_id] do
      ap_id when is_binary(ap_id) ->
        rows
        |> Enum.group_by(&Bonfire.Files.Fasp.provider_for(&1.media_type))
        |> Enum.flat_map(fn
          {nil, _rows} -> []
          {peer, rows} -> queue_provider_job(peer, rows, ap_id, opts)
        end)

      _ ->
        []
    end
  end

  defp queue_provider_job(peer, rows, ap_id, opts) do
    held = held_by(peer.id, Enum.map(rows, & &1.id))

    case Enum.reject(rows, &(&1.id in held)) do
      [] ->
        []

      rows ->
        args =
          %{"peer_id" => peer.id, "ap_id" => ap_id, "media_ids" => Enum.map(rows, & &1.id)}
          |> put_user_id(opts)

        [insert_job(args)]
    end
  end

  @doc "The ids, among `media_ids`, of the media that already have a hold with the peer `peer_id` (a hold's `id` is its media's id), whatever its status."
  def held_by(peer_id, media_ids) do
    import Ecto.Query

    Bonfire.Common.Config.repo().all(
      from(h in Bonfire.Files.Hold,
        where: h.peer_id == ^peer_id and h.id in ^media_ids,
        select: h.id
      )
    )
  end

  defp insert_job(args),
    do: Bonfire.Common.TestInstanceRepo.oban_insert(RemoteMediaWorker.new(args))

  defp job_args(media, opts), do: put_user_id(%{"media_id" => media.id}, opts)

  defp put_user_id(args, opts) do
    case opts[:user_id] do
      nil -> args
      user_id -> Map.put(args, "user_id", user_id)
    end
  end

  # a row to be stored here, or by a provider: until it is, a page shows it as a link to its origin
  defp pending_kind?(scope, media),
    do: RemoteMediaPresets.decision(scope, media) in [:local_cache, :fasp_cache]

  @doc "Whether a row is a link to a remote file with nothing stored, and a media type that has a definition: a row that needs a file. A row found by URL that holds a stored file (of the same definition, see `Media.reusable?/2`) needs none."
  def needs_file?(%Media{file: nil, path: "http" <> _, media_type: media_type}) do
    match?(
      module when is_atom(module) and not is_nil(module),
      Files.definition_module(%{media_type: media_type})
    )
  end

  def needs_file?(_), do: false

  @doc """
  Marks, in memory only, each row (or each of a list of them) that is to be stored here and is not yet, so that a page shows it as a link to its origin (see `pending?/1`): it needs a file, was made after this instance recorded its cutoff, and the presets keep it here in the `scope` of the object it is shown with. A nil or unknown scope marks nothing, and so does a row that carries `stays_link_key/0` (its saver chose to keep it as a link).
  """
  def mark_pending(media, scope) when is_list(media),
    do: Enum.map(media, &mark_pending(&1, scope))

  def mark_pending(%Media{} = media, scope) do
    with true <- needs_file?(media),
         false <- stays_link?(media),
         decision when decision in [:local_cache, :fasp_cache] <-
           RemoteMediaPresets.decision(scope, media),
         true <- Bonfire.Common.Settings.IdCutoffs.after?(@cutoff_key, media.id) do
      metadata = Map.put(media.metadata || %{}, @pending_key, true)

      # the decision is kept in the mark, so that showing the link needs no query
      metadata =
        if decision == :fasp_cache, do: Map.put(metadata, @provider_key, true), else: metadata

      %{media | metadata: metadata}
    else
      _ -> media
    end
  end

  # an attachment row that holds its media
  def mark_pending(%{media: %Media{} = media} = row, scope),
    do: %{row | media: mark_pending(media, scope)}

  def mark_pending(other, _scope), do: other

  defp stays_link?(%Media{metadata: %{} = metadata}), do: metadata[@stays_link_key] == true
  defp stays_link?(_), do: false

  @doc "Whether a row was marked by `mark_pending/2` and still has no file."
  def pending?(%Media{metadata: %{@pending_key => true}} = media), do: needs_file?(media)
  def pending?(_), do: false

  @doc """
  The URL a page links a pending row (`pending?/1`) to: for a row a media provider is to store, our `/files/redir/remote/<media id>` URL (following it checks the provider on demand and lands on its copy, or on the origin or a placeholder as the kind's `fallback_<kind>` says, so the origin is contacted only on a click), else the row's origin.

  Limits: it reads the mark that `mark_pending/2` set in memory, so a row that was not marked gets its origin; the redir URL needs the `remote` lookup storage (see `Bonfire.Files.redir_url/2`, which has it without config unless config sets its own `remote`); the URL is a path, not absolute.
  """
  def pending_link_url(%Media{metadata: %{@provider_key => true}, id: id} = media)
      when is_binary(id) do
    if pending?(media),
      do: Files.redirect_entrepot_url(id, "remote"),
      else: Files.inline_url(media)
  end

  def pending_link_url(%Media{} = media), do: Files.inline_url(media)
end
