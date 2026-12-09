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

  # rows of an older id than this instance's cutoff were made before the presets existed, and nothing queued a job for them
  @cutoff_key :remote_media_presets_since

  @doc "Queues a job for each Media row in `uploaded_media` (a row, or a list of them, possibly nested and holding `nil`) that is a link to a remote file with nothing stored, whose media type has a definition (a link preview has none), and that the presets keep here in the given `:scope` (`:direct`, `:non_public` or `:public`; without one, or with an unknown one, nothing is queued).

  With the `:user_id` option, each job carries it as `user_id` in its args: the local user the file is for, so the job shows on that user's own status page. The worker ignores it."
  def queue(uploaded_media, opts \\ []) do
    scope = opts[:scope]

    uploaded_media
    |> List.wrap()
    |> List.flatten()
    |> Enum.filter(&(needs_file?(&1) and cache?(scope, &1)))
    |> Enum.map(
      &Bonfire.Common.TestInstanceRepo.oban_insert(RemoteMediaWorker.new(job_args(&1, opts)))
    )
  end

  # TODO: a FASP stores what `:fasp_cache` names; until mode 2 exists it is stored here, which is also where it falls back to when a FASP fails
  defp cache?(scope, media),
    do: RemoteMediaPresets.decision(scope, media) in [:local_cache, :fasp_cache]

  defp job_args(media, opts) do
    case opts[:user_id] do
      nil -> %{"media_id" => media.id}
      user_id -> %{"media_id" => media.id, "user_id" => user_id}
    end
  end

  @doc "Whether a row is a link to a remote file with nothing stored, and a media type that has a definition: a row that needs a file. A row found by URL that holds a stored file (of the same definition, see `Media.reusable?/2`) needs none."
  def needs_file?(%Media{file: nil, path: "http" <> _, media_type: media_type}) do
    match?(
      module when is_atom(module) and not is_nil(module),
      Files.definition_module(%{media_type: media_type})
    )
  end

  def needs_file?(_), do: false

  @doc """
  Marks, in memory only, each row (or each of a list of them) that is to be stored here and is not yet, so that a page shows it as a link to its origin (see `pending?/1`): it needs a file, was made after this instance recorded its cutoff, and the presets keep it here in the `scope` of the object it is shown with. A nil or unknown scope marks nothing.
  """
  def mark_pending(media, scope) when is_list(media),
    do: Enum.map(media, &mark_pending(&1, scope))

  def mark_pending(%Media{} = media, scope) do
    if needs_file?(media) and cache?(scope, media) and
         Bonfire.Common.Settings.IdCutoffs.after?(@cutoff_key, media.id) do
      %{media | metadata: Map.put(media.metadata || %{}, @pending_key, true)}
    else
      media
    end
  end

  # an attachment row that holds its media
  def mark_pending(%{media: %Media{} = media} = row, scope),
    do: %{row | media: mark_pending(media, scope)}

  def mark_pending(other, _scope), do: other

  @doc "Whether a row was marked by `mark_pending/2` and still has no file."
  def pending?(%Media{metadata: %{@pending_key => true}} = media), do: needs_file?(media)
  def pending?(_), do: false
end
