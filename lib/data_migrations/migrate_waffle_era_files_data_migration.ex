defmodule Bonfire.Files.DataMigrations.MigrateWaffleEraFiles do
  @moduledoc """
  Gives each media Waffle stored (a `path` that isn't a URL, no `file`) the `%Entrepot.Locator{}` of its file, as `Bonfire.Files.LegacyWaffleHelpers.legacy_locator/3` builds it, so its URL, local path and deletion go through its `file` like a new upload's. No file is copied or moved, and `path` stays as it is.

  The uploader of each row comes from `metadata["module"]`, else from what references it, else from the folder its file is in (`Bonfire.Files.LegacyWaffleHelpers.place_rows/1`). A row nothing places, or whose file is missing on Disk, keeps no `file` and is logged, so the compat paths still serve it. Safe to re-run: a row with a `file` is no longer selected, and the write never overwrites one.
  """

  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  use DataMigration

  alias Bonfire.Files.LegacyWaffleHelpers
  alias Bonfire.Files.Media

  @impl DataMigration
  def base_query do
    from(m in Media,
      where: not is_nil(m.path) and not ilike(m.path, "http%") and is_nil(m.file),
      select: %{
        id: m.id,
        path: m.path,
        creator_id: m.creator_id,
        media_type: m.media_type,
        metadata: m.metadata
      }
    )
  end

  @impl DataMigration
  def config, do: config([])

  # `opts[:async]` lets a test wait for the run
  @impl DataMigration
  def config(opts) do
    %DataMigration.Config{
      # in the background, so boot isn't blocked: an old instance has tens of thousands of these rows, each batch needing a few queries and a storage listing
      async: Keyword.get(opts, :async, true),
      batch_size: 100,
      throttle_ms: 200,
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
    placements = LegacyWaffleHelpers.place_rows(rows)

    Enum.each(rows, fn row ->
      with {definition, placement} <- Map.get(placements, row.id),
           {:ok, locator} <- LegacyWaffleHelpers.locator(row, definition, placement) do
        # `is_nil(file)`: never overwrite what an upload or another run just wrote
        repo.update_all(from(m in Media, where: m.id == ^row.id and is_nil(m.file)),
          set: [file: locator]
        )
      else
        {:error, :not_found} ->
          warn(row.id, "Waffle-era file not found, leaving the media as it is")

        # not placed: logged by `LegacyWaffleHelpers.place_rows/1`
        nil ->
          nil
      end
    end)

    :ok
  end
end
