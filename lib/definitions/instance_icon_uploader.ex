# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.InstanceIconUploader do
  @moduledoc """
  Uploader for the instance icon used in navigation, favicons, and social previews.

  Raster uploads are kept large enough for high-density displays without making every avatar use the same larger payload. Vector uploads are sanitised (see `Bonfire.Files.MediaEdit.sanitize_svg/0`) and rasterised for consumers that require a bitmap.
  """

  use Bonfire.Files.Definition

  @versions [:default]

  @doc false
  def transform(:default, {%{file_name: "http" <> _ = filename}, _scope}) do
    debug(filename, "do not transform")
    :noaction
  end

  @doc false
  def transform(:default, {%{file_name: filename, path: path}, scope}) do
    # an animated PNG is not cropped or resized (it would lose its frames): stored as it is, or refused when bigger than the icon
    (Bonfire.Files.MediaEdit.apng_transform(path, max_size(), max_size(), scope) ||
       Bonfire.Files.ServingSize.keep(filename, path, {:crop, max_size(), max_size()}, scope) ||
       Bonfire.Files.MediaEdit.thumbnail(filename, max_size(), scope))
    |> debug() ||
      :noaction
  end

  @doc "Returns the maximum width and height of a raster instance icon."
  def max_size do
    Config.declare_and_get(
      [
        category: :image_sizes,
        order: 5,
        name: l("Maximum width and height of the instance icon"),
        unit: l("pixels"),
        description:
          l("Set a maximum width/height for automatically resizing the instance icon."),
        scopes: [:instance],
        access: [read: :edit],
        type: :integer,
        min: 1
      ],
      [Bonfire.Files, :max_sizes, :instance_icon, :size],
      512
    )
  end

  def preset_size, do: {max_size(), max_size()}

  @doc "Returns the storage directory used for instance icons."
  def prefix_dir, do: "instance_icons"

  @impl true
  def allowed_media_types do
    Bonfire.Common.Config.get_ext(
      :bonfire_files,
      [__MODULE__, :allowed_media_types],
      [
        "image/png",
        "image/jpeg",
        "image/gif",
        "image/svg+xml",
        "image/tiff",
        "image/webp"
      ]
    )
  end

  @impl true
  def max_file_size, do: Bonfire.Files.ServingSize.max_upload_size()
end
