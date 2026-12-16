# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ServingSize do
  @moduledoc """
  The largest image file the instance serves as it is (the serving size), the upload limit that follows from it (the serving size times a ratio), and the metadata check an image passes to be kept as it was uploaded.

  Three instance settings, all in the upload limits of the media page:
  - `[:bonfire_files, :max_image_serving_size]` (MB, default 0.5)
  - `[:bonfire_files, :image_upload_ratio]` (default 20, so the default upload limit is 10 MB)
  - `[:bonfire_files, :keep_image_metadata_except_location]` (off by default; see `metadata_check/0`)

  The fourth setting of a kept original, `[:bonfire_files, :strip_author_metadata]`, is read by `Bonfire.Files.MediaEdit.strip_author_metadata?/0`.

  The image definitions that take part are `Bonfire.Files.ImageUploader`, `BannerUploader`, `IconUploader` and `InstanceIconUploader`: their `max_file_size/0` is `max_upload_size/0`. `EmojiUploader` and `Bonfire.Files.FaviconStore` have their own limits and don't take part. Images only: videos and documents keep their own limits.
  """
  use Bonfire.Common.Config
  use Bonfire.Common.Localise

  @serving_keys [:bonfire_files, :max_image_serving_size]
  @env_var "UPLOAD_LIMIT_IMAGES"

  @doc """
  The serving size in bytes: the largest image file that is stored as it was uploaded (when it also passes the metadata check and is close to the size it would be resized to).

  In this order: the serving size setting when it is set; else, when the environment variable `UPLOAD_LIMIT_IMAGES` (MB) is set to a whole number above 0, that limit divided by the ratio; else the default of 0.5 MB. The old setting `[:bonfire_files, :max_user_images_file_size]` is not read. A limit for another kind of file (videos, documents) is not changed by this.
  """
  def serving_size do
    case source() do
      {:env, limit_mb} -> to_bytes(limit_mb / upload_ratio())
      {_, serving_mb} -> to_bytes(serving_mb)
    end
  end

  @doc """
  The upload limit of an image in bytes, which is the `max_file_size/0` of the image definitions.

  In this order: the serving size setting when it is set, times the ratio; else the environment variable `UPLOAD_LIMIT_IMAGES` (MB, a whole number above 0), as it is; else the default serving size times the ratio, which is 10 MB when nothing is set (it was 5 MB before the serving size existed). A value stored under the old setting `[:bonfire_files, :max_user_images_file_size]` is not read. An image over the limit is refused at upload, not resized.
  """
  def max_upload_size do
    case source() do
      {:env, limit_mb} -> to_bytes(limit_mb)
      {_, serving_mb} -> to_bytes(serving_mb * upload_ratio())
    end
  end

  @doc """
  How many times the serving size an image upload may be (`[:bonfire_files, :image_upload_ratio]`, default 20). Applies to uploads made after it is saved. A high ratio lets members upload large images that are then re-encoded (which costs the server time and memory); at 1 an upload can't be bigger than what would be kept as it is.
  """
  def upload_ratio do
    Config.declare_and_get(
      [
        category: :upload_limits,
        order: 4,
        name: l("Image upload limit, as a multiple of the largest image file served"),
        description:
          l(
            "The image upload limit is \"Largest image file served as it is\" times this number. For example, with that set to 0.5 MB and this one to 20, people can upload images up to 10 MB, and the server resizes anything over 0.5 MB. A higher number lets people post higher quality photos straight from their phone or camera, but each one takes the server more work to resize."
          ),
        scopes: [:instance],
        access: [read: :edit],
        type: :integer,
        min: 1
      ],
      [:bonfire_files, :image_upload_ratio],
      # a literal, not a module attribute: the settings registry reads the default from the source, and can't evaluate an attribute
      20
    )
  end

  @doc """
  The metadata an image may carry to be kept as it was uploaded, from the toggle `[:bonfire_files, :keep_image_metadata_except_location]`: `:any` (the toggle off, the default) keeps only an image with no EXIF, XMP or IPTC block (see `Bonfire.Files.EmbeddedMetadata`); `:location` (the toggle on) keeps an image that has no location in it (see `Bonfire.Files.LocationMetadata`), whatever else it carries. An image that does not pass is re-encoded, which removes its metadata.

  A caller can ask for `:location` for one upload, whatever the setting, with the upload option `metadata_check: :location` (for example the instance icon and banner); `:any` can't be asked for that way, as it is the stricter one.
  """
  def metadata_check do
    if Config.declare_and_get(
         [
           category: :upload_limits,
           order: 7,
           name: l("Details in photos"),
           description:
             l(
               "For photos served as they are (see \"Largest image file served as it is\"). Bigger photos are resized, which removes their details."
             ),
           scopes: [:instance],
           access: [read: :edit],
           type: :boolean,
           widget: :radios,
           labels: %{
             false:
               l(
                 "Remove all details, like the camera, the date and the place. To do this, a photo is sometimes re-saved at a slightly lower quality."
               ),
             true:
               l(
                 "Keep details like the camera and the date, which anyone who downloads a photo can read. A photo that shows where it was taken is re-saved without any details."
               )
           }
         ],
         [:bonfire_files, :keep_image_metadata_except_location],
         false
       ) == true,
       do: :location,
       else: :any
  end

  @keepable_exts ~w(jpg jpeg png webp gif)

  @doc """
  Whether an image upload is stored as it is, or stripped of its metadata without re-encoding it, which a definition's `:default` transform asks before it re-encodes: `:noaction` (store the upload untouched), a transformation (store the stripped copy it makes, see `strip/3`) or `nil` (go on to the usual transformation).

  `box` is the `{kind, width, height}` of the definition, `:fit` (the whole picture resized into the box) or `:crop` (the box filled and cut), as in `Bonfire.Files.MaxVersion.boxes/0`. `scope` is the upload's scope: its type is the one found in the bytes, and an upload option `metadata_check: :location` in it (see `metadata_check/0`) asks for that check whatever the setting.

  All of these must hold, else `nil`:
  - the image is a JPEG, PNG, WebP or GIF (an SVG, HEIC and the like have their own transformation; an animated PNG is dealt with before this, by `Bonfire.Files.MediaEdit.apng_transform/4`)
  - the file is at or under the serving size (`serving_size/0`)
  - its size can be read (`Bonfire.Files.MediaEdit.dimensions/1`, which reads the header bytes when no tool is installed), and it is close to the box. For a `:fit` box that is: fewer than `Bonfire.Files.MaxVersion.reuse_pixel_factor/0` times the pixels of its size fitted into the box (`MaxVersion.reuse_ratio?/3`), the same leeway as the reuse of the largest stored file, so an original a little bigger than the box is kept. For a `:crop` box it is: no side outside the box, as the definition would cut it
  - it passes the metadata check (`metadata_check/0`), after being stripped where the check is `:any` (`strip/3`)
  - it is not cut short: it ends where its format says (`Bonfire.Files.ImageHeader.complete?/1`: a PNG's `IEND`, a JPEG's end marker, a WebP's RIFF size)

  Limits: this does not decode the image, so a file whose header and end are sound but whose data in the middle is damaged is kept as long as it passes (a resize would have refused it). With no resize tool, this is also what lets an upload through: an upload that is not kept is refused as before (`:no_image_tool`).
  """
  def keep(filename, path, {_kind, _width, _height} = box, scope) when is_binary(path) do
    with ext when ext in @keepable_exts <- Bonfire.Files.MediaEdit.image_ext(filename, scope),
         {:ok, %{size: bytes}} <- File.stat(path),
         true <- bytes <= serving_size(),
         {_, _} = size <- Bonfire.Files.MediaEdit.dimensions(path),
         true <- close_to_box?(size, box),
         true <- Bonfire.Files.ImageHeader.complete?(path) do
      strip(filename, path, scope)
    else
      _ -> nil
    end
  end

  # a `:fit` definition resizes the whole picture into the box: an original within the reuse leeway of its fitted size is close enough
  defp close_to_box?(size, {:fit, _, _} = box) do
    Bonfire.Files.MaxVersion.reuse_ratio?(
      size,
      Bonfire.Files.MaxVersion.size(size, [box]),
      Bonfire.Files.MaxVersion.reuse_pixel_factor()
    )
  end

  # a `:crop` definition cuts what is outside the box: only an original with nothing outside it is left as it is
  defp close_to_box?({width, height}, {:crop, box_width, box_height}),
    do: width <= box_width and height <= box_height

  @doc """
  What to do with an image that is to be kept, as far as its metadata goes: `:noaction` (store it as it is), a transformation (store what it makes), or `nil` (don't keep it: re-encode it).

  The image type is the one found in the bytes (`scope.file_info.media_type`), else the one of `filename`: JPEG, PNG (animated or not), WebP or GIF. With the check `:location` (the setting, or the upload option in `scope`, see `metadata_check/0`) nothing is stripped: the file is kept as it is when it has no location, else `nil`. With the check `:any`: a file with no EXIF, XMP or IPTC block is kept as it is; one with a block is stripped without re-encoding it (`Bonfire.Files.MediaEdit.strip_to_file/3`: `exiftool`, else `jpegtran` for a JPEG, `webpmux` for a WebP, `gifsicle` for a GIF, the colour profile kept where the tool can), and the stripped copy is kept when `Bonfire.Files.EmbeddedMetadata.find/1` finds nothing left in it.

  Limits: `nil` (so a re-encode, which removes the metadata) when no tool can strip the type (a PNG with no `exiftool`), when it fails, when something is left, or when the file's EXIF orientation is not 1 or can't be read (removing the EXIF of a turned picture would show it turned, and a re-encode turns the pixels). A GIF has no orientation. The setting `strip_author_metadata` is read by the exiftool strip and by `EmbeddedMetadata.find/1`, not here: when it is off, a kept original keeps its EXIF Artist and Copyright tags and ICC profile; when it is on, all metadata is removed. The other strip tools (jpegtran, gifsicle, webpmux) remove those tags in either case. The stripped copy is a temporary file marked as one, like the output of a re-encode; one whose transformation is never run (the upload is refused first) stays in the temporary directory.
  """
  def strip(filename, path, scope) do
    if location_check?(scope) do
      if is_nil(Bonfire.Files.LocationMetadata.find(path)), do: :noaction
    else
      case Bonfire.Files.EmbeddedMetadata.find(path) do
        nil -> :noaction
        _found -> strip_to_temp_file(filename, path, scope)
      end
    end
  end

  defp location_check?(scope),
    do: (is_map(scope) and scope[:metadata_check] == :location) or metadata_check() == :location

  defp strip_to_temp_file(filename, path, scope) do
    with true <- upright?(Bonfire.Files.MediaEdit.image_ext(filename, scope), path),
         {:ok, stripped} <- Bonfire.Files.MediaEdit.strip_to_file(path, filename, scope) do
      if is_nil(Bonfire.Files.EmbeddedMetadata.find(stripped)) do
        fn _version, %Entrepot.LocalFile{} = file ->
          {:ok, %Entrepot.LocalFile{file | path: stripped, is_tempfile?: true}}
        end
      else
        File.rm(stripped)
        nil
      end
    else
      _ -> nil
    end
  end

  # a GIF has no orientation; for the others, an orientation of 1, or none, is upright, and one that can't be read is not taken as upright
  defp upright?("gif", _path), do: true

  defp upright?(_ext, path), do: Bonfire.Files.MediaEdit.exif_orientation(path) in [nil, 1]

  # where the limit comes from: the setting (`:set`), the environment variable (`:env`, in MB: a limit and not a serving size), or the default
  defp source do
    serving_mb =
      Config.declare_and_get(
        [
          category: :upload_limits,
          order: 6,
          name: l("Largest image file served as it is"),
          description:
            l(
              "An image file up to this size keeps its original quality: it is served as uploaded, without being resized or re-saved, if its width and height are close to the size it is shown at. A bigger image is resized, so it loads faster but can look a little softer. For example, at 0.5 MB a phone photo (often 2 to 5 MB) is resized, and an image already compressed for the web is kept as it is."
            ),
          scopes: [:instance],
          access: [read: :edit],
          type: :float,
          min: 0.01,
          unit: "MB"
        ],
        @serving_keys,
        # a literal, as for the ratio
        0.5
      )

    cond do
      not is_nil(Config.get(@serving_keys)) -> {:set, serving_mb}
      limit_mb = env_limit_mb() -> {:env, limit_mb}
      true -> {:default, serving_mb}
    end
  end

  # `UPLOAD_LIMIT_IMAGES` is read here, not through a declared setting: its value is a limit, which the old setting held and the page no longer shows, and nothing else loads it
  defp env_limit_mb do
    with value when is_binary(value) <- Bonfire.Common.EnvSecrets.env_or_file(@env_var),
         {mb, ""} when mb > 0 <- value |> String.trim() |> Integer.parse() do
      mb
    else
      _ -> nil
    end
  end

  defp to_bytes(mb), do: round(mb * 1_000_000)
end
