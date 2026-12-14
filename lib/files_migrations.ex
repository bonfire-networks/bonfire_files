defmodule Bonfire.Files.Migrations do
  @moduledoc false
  import Ecto.Migration
  import Needle.Migration
  alias Bonfire.Files

  @files_table Files.__schema__(:source)

  # create_files_table/{0,1}

  defp make_files_table(exprs) do
    quote do
      import Needle.Migration

      Needle.Migration.create_mixin_table Bonfire.Files do
        add_pointer(:media_id, :strong, Needle.Pointer, primary_key: true)

        unquote_splicing(exprs)
      end
    end
  end

  defmacro create_files_table(), do: make_files_table([])
  defmacro create_files_table(do: {_, _, body}), do: make_files_table(body)

  def drop_files_table(), do: drop_mixin_table(Files)

  def migrate_files_media_index(dir \\ direction(), opts \\ [])

  def migrate_files_media_index(:up, opts),
    do: create_if_not_exists(index(@files_table, [:media_id], opts))

  def migrate_files_media_index(:down, opts),
    do: drop_if_exists(index(@files_table, [:media_id], opts))

  @doc """
  Adds the `primary_image` flag (a cover image of the object) to the link of an object to a media. Null means not the cover.
  """
  def add_primary_image_column() do
    alter table(@files_table) do
      add_if_not_exists(:primary_image, :boolean, null: true)
    end
  end

  def drop_primary_image_column() do
    alter table(@files_table) do
      remove_if_exists(:primary_image, :boolean)
    end
  end

  defp mf(:up) do
    quote do
      Bonfire.Files.Migrations.create_files_table()
      Bonfire.Files.Migrations.migrate_files_media_index()
    end
  end

  defp mf(:down) do
    quote do
      Bonfire.Files.Migrations.migrate_files_media_index()
      Bonfire.Files.Migrations.drop_files_table()
    end
  end

  defmacro migrate_files() do
    quote do
      if Ecto.Migration.direction() == :up,
        do: unquote(mf(:up)),
        else: unquote(mf(:down))
    end
  end

  defmacro migrate_files(dir), do: mf(dir)
end

defmodule Bonfire.Files.Media.Migrations do
  @moduledoc false
  use Ecto.Migration
  import Needle.Migration
  use Needle.Migration.Indexable
  alias Bonfire.Files.Media

  @media_table Media.__schema__(:source)

  defp make_media_table(exprs) do
    quote do
      require Needle.Migration

      Needle.Migration.create_pointable_table Media do
        add_pointer(:creator_id, :strong, Needle.Pointer, null: false)

        Ecto.Migration.add(:path, :text, null: true)
        Ecto.Migration.add(:file, :jsonb)
        Ecto.Migration.add(:size, :bigint, null: false)
        # see https://stackoverflow.com/a/643772 for size
        Ecto.Migration.add(:media_type, :string, null: false, size: 255)
        Ecto.Migration.add(:metadata, :jsonb)
        Ecto.Migration.add(:deleted_at, :utc_datetime_usec)

        unquote_splicing(exprs)
      end
    end
  end

  defmacro create_media_table(), do: make_media_table([])
  defmacro create_media_table(do: {_, _, body}), do: make_media_table(body)

  def drop_media_table(), do: drop_pointable_table(Media)

  defp make_media_path_index(opts \\ []) do
    quote do
      Ecto.Migration.create_if_not_exists(
        Ecto.Migration.index("bonfire_files_media", [:path], unquote(opts))
      )
    end
  end

  def drop_media_path_index(opts \\ []) do
    drop_if_exists(Ecto.Migration.constraint("bonfire_files_media", :path, opts))
  end

  def add_media_creator_index do
    create_index_for_pointer(@media_table, :creator_id)
  end

  @media_source_urls_index "bonfire_files_media_metadata_urls_gin_index"

  @doc """
  A partial GIN index on `metadata -> 'urls'` so `get_by_source_url/1`'s `metadata -> 'urls' ? $1` lookup uses a bitmap index scan instead of a full-table scan. Partial (`WHERE deleted_at IS NULL`) and only rows that actually carry a `urls` list contribute entries, so the index stays small.

  Built `CONCURRENTLY` by default (set `DB_MIGRATE_INDEXES_CONCURRENTLY=false` to build in-transaction); the migration must set `@disable_ddl_transaction true` + `@disable_migration_lock true` for that.
  """
  def add_media_source_urls_index do
    concurrently =
      if System.get_env("DB_MIGRATE_INDEXES_CONCURRENTLY") != "false",
        do: "CONCURRENTLY",
        else: ""

    execute(
      "CREATE INDEX #{concurrently} IF NOT EXISTS #{@media_source_urls_index} ON #{@media_table} USING gin ((metadata -> 'urls')) WHERE deleted_at IS NULL;"
    )
  end

  def drop_media_source_urls_index do
    execute("DROP INDEX IF EXISTS #{@media_source_urls_index};")
  end

  @media_original_hash_index "bonfire_files_media_original_hash_index"

  @doc """
  A partial btree index on the hash of the original upload and the definition (`metadata->>'original_hash'`, `metadata->>'module'`), for `Bonfire.Files.Media.get_by_original_hash/1` (by its first column). Only live rows that carry a hash contribute entries.

  Built `CONCURRENTLY` by default as `add_media_source_urls_index/0`, so the migration must set `@disable_ddl_transaction true` + `@disable_migration_lock true`.
  """
  def add_media_original_hash_index do
    concurrently =
      if System.get_env("DB_MIGRATE_INDEXES_CONCURRENTLY") != "false",
        do: "CONCURRENTLY",
        else: ""

    execute(
      "CREATE INDEX #{concurrently} IF NOT EXISTS #{@media_original_hash_index} ON #{@media_table} ((metadata->>'original_hash'), (metadata->>'module')) WHERE deleted_at IS NULL AND (metadata->>'original_hash') IS NOT NULL;"
    )
  end

  def drop_media_original_hash_index do
    execute("DROP INDEX IF EXISTS #{@media_original_hash_index};")
  end

  @media_file_index "bonfire_files_media_file_index"

  @doc """
  A partial index on the storage and the id of the stored file (`file->>'storage'`, `file->>'id'`), for `Bonfire.Files.Media.stored_file_shared?/1`. Only live rows with a file contribute entries. Built `CONCURRENTLY` as `add_media_source_urls_index/0`.
  """
  def add_media_file_index do
    concurrently =
      if System.get_env("DB_MIGRATE_INDEXES_CONCURRENTLY") != "false",
        do: "CONCURRENTLY",
        else: ""

    execute(
      "CREATE INDEX #{concurrently} IF NOT EXISTS #{@media_file_index} ON #{@media_table} ((file->>'storage'), (file->>'id')) WHERE file IS NOT NULL AND deleted_at IS NULL;"
    )
  end

  def drop_media_file_index do
    execute("DROP INDEX IF EXISTS #{@media_file_index};")
  end

  defp mc(:up) do
    quote do
      unquote(make_media_table([]))
      unquote(make_media_path_index())
      Bonfire.Files.Media.Migrations.add_media_creator_index()
    end
  end

  defp mc(:down) do
    quote do
      Bonfire.Files.Media.Migrations.drop_media_path_index()
      Bonfire.Files.Media.Migrations.drop_media_table()
    end
  end

  defmacro migrate_media() do
    quote do
      if Ecto.Migration.direction() == :up,
        do: unquote(mc(:up)),
        else: unquote(mc(:down))
    end
  end

  defmacro migrate_media(dir), do: mc(dir)

  @doc """
  Alters the path column in bonfire_files_media table to allow NULL values.
  """
  def change_path_to_nullable() do
    alter table("bonfire_files_media") do
      modify :path, :text, null: true
    end
  end

  @doc """
  Widens the size column of the bonfire_files_media table to bigint, for files over 2 GiB (eg. a long PeerTube video). This rewrites the table.
  """
  def change_size_to_bigint() do
    alter table("bonfire_files_media") do
      modify :size, :bigint, null: false, from: {:integer, null: false}
    end
  end
end
