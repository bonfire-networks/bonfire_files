defmodule Bonfire.Files.DataMigrations.HashStoredFiles do
  @moduledoc """
  Records the `original_hash` of the Media uploaded before hashes were recorded, so a new upload of the same bytes reuses their file (see `Bonfire.Files.OriginalHash`).

  Only a document (`Bonfire.Files.DocumentUploader`, which stores the bytes unchanged) on Disk qualifies: any other definition transforms the file, so its stored bytes are not the original's and cannot give the hash. A row whose file is missing is logged and left as it is. A row whose hash another live row already holds (two old uploads of the same bytes, or a row that reuses another's file) is left too, so a hash stays on one row. Safe to re-run: a row with a hash is no longer selected, and the write never overwrites one.
  """

  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  use DataMigration

  alias Bonfire.Files.Media
  alias Bonfire.Files.OriginalHash

  @disk "Elixir.Entrepot.Storages.Disk"
  @document "Elixir.Bonfire.Files.DocumentUploader"

  @impl DataMigration
  def base_query do
    from(m in Media,
      where:
        fragment("?->>'storage' = ?", m.file, @disk) and
          fragment("?->>'module' = ?", m.metadata, @document) and
          fragment("?->>'original_hash' IS NULL", m.metadata) and is_nil(m.deleted_at),
      select: %{id: m.id, file: m.file}
    )
  end

  @impl DataMigration
  def config, do: config([])

  # `opts` lets a test wait for the run (`async: false`) and not sleep between batches
  @impl DataMigration
  def config(opts) do
    %DataMigration.Config{
      # in the background, so boot isn't blocked: every row's file is read once
      async: Keyword.get(opts, :async, true),
      batch_size: Keyword.get(opts, :batch_size, 50),
      throttle_ms: Keyword.get(opts, :throttle_ms, 200),
      repo: Bonfire.Common.Repo,
      first_id: "00000000000000000000000000"
    }
  end

  @impl DataMigration
  def migrate(rows), do: migrate(rows, [])

  # `opts[:repo]` is the repo the migration runs on (the migration passes its own `repo/0`), else the normal one
  @impl DataMigration
  def migrate(rows, opts) do
    repo = Keyword.get(opts, :repo, Bonfire.Common.Repo)

    Enum.each(rows, fn row ->
      with path when is_binary(path) <- Entrepot.Upload.path(row.file),
           {:ok, hash} <- OriginalHash.of_file(path) do
        write_unless_held(repo, row, hash)
      else
        other ->
          warn(other, "stored file not readable, leaving the media #{row.id} without a hash")
      end
    end)

    :ok
  end

  defp write_unless_held(repo, row, hash) do
    case Media.get_by_original_hash(hash, Bonfire.Files.DocumentUploader) do
      {:ok, _other_row} ->
        :ok

      _ ->
        # `original_hash IS NULL`: never overwrite what an upload or another run just wrote
        repo.update_all(
          from(m in Media,
            where: m.id == ^row.id and fragment("?->>'original_hash' IS NULL", m.metadata),
            update: [
              set: [
                metadata:
                  fragment(
                    "jsonb_set(coalesce(?, '{}'::jsonb), '{original_hash}', to_jsonb(?::text))",
                    m.metadata,
                    ^hash
                  )
              ]
            ]
          ),
          []
        )
    end
  end
end
