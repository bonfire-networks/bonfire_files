defmodule Bonfire.Files.Repo.Migrations.CreateFilesHold do
  @moduledoc false
  use Ecto.Migration
  import Bonfire.Files.Hold.Migrations

  def up(), do: migrate_hold(:up)
  def down(), do: migrate_hold(:down)
end
