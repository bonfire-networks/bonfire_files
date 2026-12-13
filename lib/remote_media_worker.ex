defmodule Bonfire.Files.RemoteMediaWorker do
  @moduledoc """
  Stores the file of one remote attachment on its row (see `Bonfire.Files.cache_remote/2`). One job per row, in a queue of its own, so a slow origin holds no other work. A failed fetch is not tried again: the row stays a link to its origin.
  """
  use Oban.Worker,
    queue: :remote_media,
    max_attempts: 1

  use Bonfire.Common.Config
  import Untangle

  alias Bonfire.Files
  alias Bonfire.Files.Media
  alias Bonfire.Files.Hold
  alias Bonfire.Files.RemoteMediaPresets

  import Bonfire.Common.Utils, only: [maybe_apply: 4]
  import Bonfire.Common.Config, only: [repo: 0]

  @definitions [
    Bonfire.Files.ImageUploader,
    Bonfire.Files.VideoUploader,
    Bonfire.Files.DocumentUploader
  ]

  # the time of the row's own definition (see `definition_timeout/1`); a job whose row is gone gets the longest of all definitions, so a stale job is never cut short by a guess
  @impl Oban.Worker
  def timeout(%{args: %{"media_id" => id}}) do
    with {:ok, %Media{} = media} <- Media.one(id: id),
         module when is_atom(module) and not is_nil(module) <-
           Files.definition_module(%{media_type: media.media_type}) do
      definition_timeout(module)
    else
      _ -> longest_timeout()
    end
  end

  def timeout(_job), do: longest_timeout()

  @doc "The most a job for a file of this definition may take, in milliseconds: the fetch deadline for its max size, the time of each of its versions, and the time to store a file of its max size at the minimum rate (`:remote_media_min_store_rate`, bytes per second)."
  def definition_timeout(definition) do
    cap = Bonfire.Files.UriFetcher.cap(definition)
    min_rate = Config.get([:bonfire_files, :remote_media_min_store_rate], 100 * 1024)

    Bonfire.Files.UriFetcher.deadline(cap) +
      length(definition.versions()) * Bonfire.Files.Prepare.version_timeout(definition) +
      ceil(cap * 1_000 / min_rate)
  end

  defp longest_timeout, do: @definitions |> Enum.map(&definition_timeout/1) |> Enum.max()

  # asks a provider to store the files of one post (args as `Bonfire.Files.RemoteMedia.queue/2` makes them), and records a hold for each url it accepts. Accepting is not storing: the holds stay `:enqueued`, and no file is put on the rows. No later job checks them.
  # When the provider can't be asked or fails, the job is cancelled and each row goes where its `fallback_<kind>` knob says: `:local_cache` queues the local job for it, `:origin` leaves the link
  @impl Oban.Worker
  def perform(%{args: %{"peer_id" => peer_id, "ap_id" => ap_id, "media_ids" => ids} = args}) do
    held = Bonfire.Files.RemoteMedia.held_by(peer_id, ids)

    rows =
      for id <- ids,
          id not in held,
          {:ok, %Media{file: nil, path: "http" <> _} = media} <- [Media.one(id: id)],
          do: media

    with [_ | _] <- rows,
         %{} = row <-
           maybe_apply(Bonfire.Fasp.Peer, :get, [peer_id, :client], fallback_return: nil),
         # only here is the `Fasp.Peer` of the row made (the Peer load and the key derivation are done just for this call)
         %{} = peer <-
           maybe_apply(Bonfire.Fasp.Peer, :to_fasp, [row], fallback_return: nil) do
      case maybe_apply(Fasp.Media.Client, :store, [peer, ap_id, Enum.map(rows, & &1.path)],
             fallback_return: {:error, :no_media_provider},
             no_argument_rescue: true
           ) do
        {:ok, answered} ->
          record_holds(peer_id, rows, answered)
          :ok

        {:error, reason} ->
          warn(reason, "The media provider could not store the files of #{ap_id}")
          fall_back(rows, args)
          {:cancel, reason}
      end
    else
      [] ->
        :ok

      _no_peer ->
        warn(peer_id, "The media provider is gone: the files of #{ap_id} are not stored there")
        fall_back(rows, args)
        {:cancel, :no_peer}
    end
  end

  def perform(%{args: %{"media_id" => id}}) do
    with {:ok, %Media{file: nil, path: "http" <> _ = url} = media} <- Media.one(id: id),
         # a link preview (media type `link`, `video/embed`...) has no definition: nothing to store
         module when is_atom(module) and not is_nil(module) <-
           Files.definition_module(%{media_type: media.media_type}) do
      case Files.cache_remote(media) do
        {:ok, _filled} ->
          :ok

        {:error, reason} ->
          warn(reason, "Could not store the remote file of #{url}")
          {:cancel, reason}
      end
    else
      # the row is gone, already has its file, or is not a link to a remote file: nothing to do
      _ -> :ok
    end
  end

  defp record_holds(peer_id, rows, answered) do
    by_url = Map.new(rows, &{&1.path, &1})

    for %{url: url, id: request_id} <- answered do
      with %Media{id: id} <- by_url[url],
           {:ok, _hold} <-
             repo().insert(
               Hold.changeset(%{
                 id: id,
                 peer_id: peer_id,
                 request_id: request_id,
                 status: :enqueued
               })
             ) do
        # a `/files/redir` lookup that ran before the hold existed holds the origin's URL
        Bonfire.Common.Cache.remove("redir_lookup:#{id}")
      else
        nil -> warn(url, "The media provider answered a url that is not one we sent")
        error -> warn(error, "Could not record the hold of #{url}")
      end
    end
  end

  defp fall_back(rows, args) do
    for %Media{id: id} = media <- rows,
        RemoteMediaPresets.fallback(media) == :local_cache do
      local_args =
        case args["user_id"] do
          nil -> %{"media_id" => id}
          user_id -> %{"media_id" => id, "user_id" => user_id}
        end

      Bonfire.Common.TestInstanceRepo.oban_insert(new(local_args))
    end
  end
end
