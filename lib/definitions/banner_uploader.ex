# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.BannerUploader do
  @moduledoc """
  Uploader for larger images, for example, a profile page banner.

  Does not do any type of image resizing/thumbnailing.
  """

  use Bonfire.Files.Definition

  @versions [:default]

  # def transform(:original, _), do: :noaction

  def transform(:default, {%{file_name: "http" <> _ = filename}, _scope}) do
    debug(filename, "do not transform")
    :noaction
  end

  # an animated PNG is not cropped or resized (it would lose its frames): stored as it is, or refused when bigger than the banner
  def transform(:default, {%{file_name: filename, path: path}, scope}) do
    Bonfire.Files.MediaEdit.apng_transform(path, max_width(scope), max_height(scope), scope) ||
      Bonfire.Files.ServingSize.keep(
        filename,
        path,
        {:crop, max_width(scope), max_height(scope)},
        scope
      ) ||
      Bonfire.Files.MediaEdit.banner(filename, max_width(scope), max_height(scope), scope) ||
      :noaction
  end

  # Default to 1500x500 (a true 3:1 ratio matching the profile hero's `aspect-[3/1]`)
  # so banners stay sharp on wide/retina displays. Resizing only ever shrinks, never
  # upscales, so smaller uploads are left untouched.
  def max_width(_scope \\ nil),
    do:
      Config.declare_and_get(
        [
          category: :image_sizes,
          order: 6,
          name: l("Maximum width of banner images"),
          unit: l("pixels"),
          description: l("Set a maximum width for automatically resizing banner images."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1
        ],
        [Bonfire.Files, :max_sizes, :banner, :width],
        1500
      )

  def max_height(_scope \\ nil),
    do:
      Config.declare_and_get(
        [
          category: :image_sizes,
          order: 7,
          name: l("Maximum height of banner images"),
          unit: l("pixels"),
          description: l("Set a maximum height for automatically resizing banner images."),
          scopes: [:instance],
          access: [read: :edit],
          type: :integer,
          min: 1
        ],
        [Bonfire.Files, :max_sizes, :banner, :height],
        500
      )

  def preset_size, do: {max_width(), max_height()}

  def prefix_dir() do
    "banners"
  end

  @impl true
  def allowed_media_types do
    Bonfire.Common.Config.get_ext(
      :bonfire_files,
      # allowed types for this definition
      [__MODULE__, :allowed_media_types],
      # fallback
      ["image/png", "image/jpeg", "image/gif", "image/tiff"]
    )
  end

  @impl true
  def max_file_size, do: Bonfire.Files.ServingSize.max_upload_size()
end
