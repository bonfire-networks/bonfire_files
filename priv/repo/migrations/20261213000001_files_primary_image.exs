defmodule Bonfire.Files.Repo.Migrations.FilesPrimaryImage do
  @moduledoc false
  use Ecto.Migration

  def up, do: Bonfire.Files.Migrations.add_primary_image_column()

  def down, do: Bonfire.Files.Migrations.drop_primary_image_column()
end
