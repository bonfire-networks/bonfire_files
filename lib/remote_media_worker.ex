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

  @impl Oban.Worker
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
end
