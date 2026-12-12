# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.TestSizesUploader do
  @moduledoc "A definition with 3 sizes of one image, as `@versions` allows any name. Only for the tests of versions per definition."

  use Bonfire.Files.Definition

  @versions [:default, :large, :small]

  def transform(:default, {%{file_name: filename}, scope}),
    do: Bonfire.Files.MediaEdit.image(filename, 800, 800, scope) || :noaction

  def transform(:large, {%{file_name: filename}, scope}),
    do: Bonfire.Files.MediaEdit.image(filename, 400, 400, scope) || :noaction

  def transform(:small, {%{file_name: filename}, scope}),
    do: Bonfire.Files.MediaEdit.image(filename, 100, 100, scope) || :noaction

  def prefix_dir, do: "test_sizes"

  # what an upload of the 1000 by 900 test image comes out at, as this definition records no size of its own
  def preset_size, do: {800, 720}

  @impl true
  def allowed_media_types, do: ["image/png", "image/jpeg"]

  @impl true
  def max_file_size, do: 5_000_000
end
