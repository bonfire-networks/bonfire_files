defmodule Bonfire.Files.Repo.Migrations.OwnHolds do
  use Ecto.Migration

  # TODO: this instance's own copy of a media is read from `media.file`, so there are no own-hold rows to backfill. The data migration `Bonfire.Files.DataMigrations.OwnHolds` was removed. The file stays as a no-op so the version stays applied (or is applied) in every database.
  def up() do
    # EctoSparkles.DataMigration.Runner.run(
    #   Bonfire.Files.DataMigrations.OwnHolds,
    #   repo: repo()
    # )
    :ok
  end

  def down, do: :ok
end
