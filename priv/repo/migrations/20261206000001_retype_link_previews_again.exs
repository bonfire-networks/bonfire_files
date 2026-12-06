defmodule Bonfire.Files.Repo.Migrations.RetypeLinkPreviewsAgain do
  use Ecto.Migration

  # types again the link previews whose batch failed in the first runs: a page whose Open Graph player has its own properties (`og:video:secure_url`…) made typing it raise, which left its whole batch untyped. Both retype migrations are safe to re-run
  def up() do
    # the migration's own repo, so the change acts on the database being migrated
    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Files.DataMigrations.RetypeLinkPreviews,
      repo: repo()
    )

    EctoSparkles.DataMigration.Runner.run(
      Bonfire.Files.DataMigrations.RetypeLinkAndEmbedPreviews,
      repo: repo()
    )
  end

  def down, do: :ok
end
