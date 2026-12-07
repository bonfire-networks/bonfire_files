defmodule Bonfire.Files.RemoteMedia do
  @moduledoc """
  The local cache of remote media: the files of remote attachments are stored here instead of being linked to at their origin.

  An incoming attachment first becomes a row that links to its origin (as always); `queue/1` then queues one job for each such row, which stores the file on that same row (see `Bonfire.Files.RemoteMediaWorker`). For now it is used for the attachments of incoming direct messages only.
  """
  alias Bonfire.Files
  alias Bonfire.Files.Media
  alias Bonfire.Files.RemoteMediaWorker

  @doc "Queues a job for each Media row in `uploaded_media` (a row, or a list of them, possibly nested and holding `nil`) that is a link to a remote file with nothing stored, and whose media type has a definition (a link preview has none). Returns the results of the inserts."
  def queue(uploaded_media) do
    uploaded_media
    |> List.wrap()
    |> List.flatten()
    |> Enum.filter(&needs_file?/1)
    |> Enum.map(
      &Bonfire.Common.TestInstanceRepo.oban_insert(RemoteMediaWorker.new(%{"media_id" => &1.id}))
    )
  end

  # a row found by URL that holds a stored file (of the same definition, see `Media.reusable?/2`) needs no job
  defp needs_file?(%Media{file: nil, path: "http" <> _, media_type: media_type}) do
    match?(
      module when is_atom(module) and not is_nil(module),
      Files.definition_module(%{media_type: media_type})
    )
  end

  defp needs_file?(_), do: false
end
