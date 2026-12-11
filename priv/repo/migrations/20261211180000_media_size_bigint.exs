defmodule Bonfire.Repo.Migrations.MediaSizeBigint do
  @moduledoc false
  use Ecto.Migration

  # reversible through `modify`'s `from:`, which fails if any row holds a size over the int4 range
  def change do
    Bonfire.Files.Media.Migrations.change_size_to_bigint()
  end
end
