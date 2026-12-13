defmodule Bonfire.Files.Hold.Migrations do
  @moduledoc false
  use Ecto.Migration
  import Needle.Migration
  alias Bonfire.Files.Hold

  @hold_table Hold.__schema__(:source)

  defp make_hold_table(exprs) do
    quote do
      import Needle.Migration

      Needle.Migration.create_mixin_table Bonfire.Files.Hold do
        add_pointer(:peer_id, :strong, Bonfire.Data.ActivityPub.Peer, primary_key: true)
        add(:request_id, :string)
        add(:status, :smallint, null: false)
        add(:reason_code, :string)

        unquote_splicing(exprs)
      end
    end
  end

  defmacro create_hold_table(), do: make_hold_table([])
  defmacro create_hold_table(do: {_, _, body}), do: make_hold_table(body)

  def drop_hold_table(), do: drop_mixin_table(Hold)

  def migrate_hold_request_index(dir \\ direction(), opts \\ [])

  def migrate_hold_request_index(:up, opts),
    do: create_if_not_exists(unique_index(@hold_table, [:peer_id, :request_id], opts))

  def migrate_hold_request_index(:down, opts),
    do: drop_if_exists(unique_index(@hold_table, [:peer_id, :request_id], opts))

  defp mh(:up) do
    quote do
      Bonfire.Files.Hold.Migrations.create_hold_table()
      Bonfire.Files.Hold.Migrations.migrate_hold_request_index()
    end
  end

  defp mh(:down) do
    quote do
      Bonfire.Files.Hold.Migrations.migrate_hold_request_index()
      Bonfire.Files.Hold.Migrations.drop_hold_table()
    end
  end

  defmacro migrate_hold() do
    quote do
      if Ecto.Migration.direction() == :up,
        do: unquote(mh(:up)),
        else: unquote(mh(:down))
    end
  end

  defmacro migrate_hold(dir), do: mh(dir)
end
