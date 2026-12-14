defmodule Bonfire.Files.Repo.Migrations.FlagPrimaryImageLinks do
  use Ecto.Migration

  # copies the cover flag from the metadata of each Media to its link rows, in the background. Safe to re-run
  def up() do
    # the migration's own repo, so the change acts on the database being migrated
    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Files.DataMigrations.FlagPrimaryImageLinks,
      repo: repo()
    )
  end

  def down, do: :ok
end
