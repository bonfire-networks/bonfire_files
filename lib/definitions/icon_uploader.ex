# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.IconUploader do
  @doc """
  Uploader for smaller image icons, usually used as avatars.

  TODO: Support resizing.
  """

  use Bonfire.Files.Definition

  @versions [:default]

  # def transform(:original, _), do: :noaction

  def transform(:default, {%{file_name: "http" <> _ = filename}, _scope}) do
    debug(filename, "do not transform")
    :noaction
  end

  def transform(:default, {%{file_name: filename, path: path}, scope}) do
    debug(filename, "transform")

    # an animated PNG is not cropped or resized (it would lose its frames): stored as it is, or refused when bigger than the icon
    (Bonfire.Files.MediaEdit.apng_transform(path, max_size(), max_size(), scope) ||
       Bonfire.Files.ServingSize.keep(filename, path, {:crop, max_size(), max_size()}, scope) ||
       Bonfire.Files.MediaEdit.thumbnail(filename, max_size(), scope))
    |> debug() ||
      :noaction
  end

  @doc "Returns the maximum width and height of an icon."
  def max_size do
    Config.declare_and_get(
      [
        category: :image_sizes,
        order: 4,
        name: l("Maximum width and height of avatar or icon images"),
        unit: l("pixels"),
        description:
          l("Set a maximum width/height for automatically resizing avatar or icon images."),
        scopes: [:instance],
        access: [read: :edit],
        type: :integer,
        min: 1
      ],
      [Bonfire.Files, :max_sizes, :icon, :size],
      142
    )
  end

  def preset_size, do: {max_size(), max_size()}

  # def transform(:small, _) do
  #   max_size = 48
  #   {:convert, "-strip -thumbnail #{max_size}x#{max_size} -gravity center -crop #{max_size}x#{max_size}+0+0 -limit area 50MB -limit disk 2MB"}
  # end

  def prefix_dir() do
    "icons"
  end

  @impl true
  def allowed_media_types do
    Bonfire.Common.Config.get_ext(
      :bonfire_files,
      # allowed types for this definition
      [__MODULE__, :allowed_media_types],
      # fallback
      ["image/png", "image/jpeg", "image/gif", "image/tiff", "image/webp"]
    )
  end

  @impl true
  def max_file_size, do: Bonfire.Files.ServingSize.max_upload_size()
end
