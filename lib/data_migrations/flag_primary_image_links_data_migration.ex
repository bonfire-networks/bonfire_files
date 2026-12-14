defmodule Bonfire.Files.DataMigrations.FlagPrimaryImageLinks do
  @moduledoc """
  Copies the cover flag that was kept in the metadata of a Media (`metadata["primary_image"]`, `true` or `"true"`) to the `primary_image` column of every link row (`bonfire_files`) of that Media, where it is kept now.

  The metadata key is left in place: nothing reads it any more, and it keeps the flag for a rollback. A Media that is the cover of one post and not of another could not exist before, so every link row of a flagged Media is flagged. Safe to re-run: the write only sets the flag on rows that don't have it.
  """

  # TODO: once every instance has run this, remove the `primary_image` key from the metadata of the Media it flagged (nothing reads it), with a `down` that puts it back on each Media with a flagged link row
  import Ecto.Query
  use Bonfire.Common.Utils
  alias EctoSparkles.DataMigration
  use DataMigration

  alias Bonfire.Files
  alias Bonfire.Files.Media

  @impl DataMigration
  def base_query do
    from(m in Media,
      where: fragment("?->>'primary_image' = 'true'", m.metadata),
      select: %{id: m.id}
    )
  end

  @impl DataMigration
  def config, do: config([])

  # `opts` lets a test wait for the run (`async: false`) and not sleep between batches
  @impl DataMigration
  def config(opts) do
    %DataMigration.Config{
      async: Keyword.get(opts, :async, true),
      batch_size: Keyword.get(opts, :batch_size, 500),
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
    media_ids = Enum.map(rows, & &1.id)

    repo.update_all(
      from(f in Files,
        where: f.media_id in ^media_ids and (is_nil(f.primary_image) or f.primary_image == false),
        update: [set: [primary_image: true]]
      ),
      []
    )

    :ok
  end
end
