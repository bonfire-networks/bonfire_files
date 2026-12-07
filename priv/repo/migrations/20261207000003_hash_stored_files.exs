defmodule Bonfire.Files.Repo.Migrations.HashStoredFiles do
  use Ecto.Migration

  # records the hash of the original of each document stored before hashes were recorded, in the background: every file is read once. Safe to re-run
  def up() do
    # the migration's own repo, so the change acts on the database being migrated
    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Files.DataMigrations.HashStoredFiles,
      repo: repo()
    )
  end

  def down, do: :ok
end
