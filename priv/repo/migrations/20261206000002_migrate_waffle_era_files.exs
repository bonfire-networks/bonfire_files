defmodule Bonfire.Files.Repo.Migrations.MigrateWaffleEraFiles do
  use Ecto.Migration

  # gives each file Waffle stored the locator of its file, in the background: an old instance has tens of thousands of them. Safe to re-run
  def up() do
    # the migration's own repo, so the change acts on the database being migrated
    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Files.DataMigrations.MigrateWaffleEraFiles,
      repo: repo()
    )
  end

  def down, do: :ok
end
