defmodule Bonfire.Files.Repo.Migrations.AddMediaOriginalHashIndex do
  @moduledoc false
  use Ecto.Migration

  # CONCURRENTLY cannot run inside a transaction, and the migration lock also opens one
  @disable_ddl_transaction true
  @disable_migration_lock true

  def up do
    Bonfire.Files.Media.Migrations.add_media_original_hash_index()
  end

  def down do
    Bonfire.Files.Media.Migrations.drop_media_original_hash_index()
  end
end
