defmodule Bonfire.Files.MaxVersion do
  @moduledoc """
  The `max` version of an uploaded image: the largest stored file of the row, from which the versions of any definition added later are made.

  It is the upload stripped of its metadata (and sanitised, for an SVG), cropped to `max_image_aspect_ratio` if it is more extreme, then shrunk only as far as the largest need of the image definitions requires, and never enlarged.

  The boxes of the definitions are instance settings, so they are read on every call through the definitions' own functions, and nothing here holds a size.
  """
  import Untangle
  use Bonfire.Common.Config
  use Bonfire.Common.Localise

  alias Bonfire.Files.{MediaEdit, Prepare, Versions}

  # `:fit` definitions resize into a box keeping the ratio; `:crop` ones fill a box and crop what is outside it
  @definitions [
    {Bonfire.Files.ImageUploader, :fit},
    {Bonfire.Files.EmojiUploader, :fit},
    {Bonfire.Files.IconUploader, :crop},
    {Bonfire.Files.InstanceIconUploader, :crop},
    {Bonfire.Files.BannerUploader, :crop}
  ]

  # a GIF is not resized, and an SVG is only sanitised: their `max` is the file the definition made
  @as_default ["image/gif", "image/svg+xml"]

  @doc "Whether an upload of this definition and type has a `max`: an image, of a definition that is one of the sizes above. A GIF is not resized, so its `max` is the file itself."
  def applies?(definition, media_type),
    do:
      List.keymember?(@definitions, definition, 0) and is_binary(media_type) and
        String.starts_with?(media_type, "image/")

  @doc "Whether the definition with this short name (`Bonfire.Files.Definition.short_name/1`, eg. `\"image\"`) is a fit one: its versions are the whole picture resized, not a cut of it. Only the definitions listed in this module are known: any other name (including `nil` or a name that is not a text) is not a fit one, so a definition added elsewhere must be listed here to count, and a crop definition (icon, banner) is never one."
  def fit_short_name?(short_name) when is_binary(short_name) do
    Enum.any?(@definitions, fn {definition, kind} ->
      kind == :fit and Bonfire.Files.Definition.short_name(definition) == short_name
    end)
  end

  def fit_short_name?(_), do: false

  @doc "The box of each image definition now, as `{kind, width, height}`."
  def boxes do
    Enum.map(@definitions, fn {definition, kind} ->
      {kind, box_width(definition), box_height(definition)}
    end)
  end

  defp box_width(definition) do
    if Code.ensure_loaded?(definition) and function_exported?(definition, :max_width, 0),
      do: definition.max_width(),
      else: definition.max_size()
  end

  defp box_height(definition) do
    if Code.ensure_loaded?(definition) and function_exported?(definition, :max_height, 0),
      do: definition.max_height(),
      else: definition.max_size()
  end

  @doc "The most extreme ratio of the long side to the short side that an upload keeps (`[:bonfire_files, :max_image_aspect_ratio]`)."
  def max_aspect_ratio do
    Config.declare_and_get(
      [
        category: :upload_limits,
        order: 5,
        name: l("How long and thin an image can be"),
        description:
          l(
            "An image whose long side is more than this many times its short side is cropped. For example, with a ratio of 6 here, a 1000 x 6000 image would be kept whole, but a longer one of 1000 x 8000 would be cut to 1000 x 6000."
          ),
        scopes: [:instance],
        access: [read: :edit],
        type: :integer,
        min: 1
      ],
      [:bonfire_files, :max_image_aspect_ratio],
      6
    )
  end

  @doc "The size of an upload once cropped to the ratio limit: the long side is cut to the limit times the short side."
  def limit_ratio({width, height}, ratio) when width > height * ratio,
    do: {height * ratio, height}

  def limit_ratio({width, height}, ratio) when height > width * ratio,
    do: {width, width * ratio}

  def limit_ratio(size, _ratio), do: size

  @doc "The size of `max` for an upload of `{width, height}`: the largest need of the `boxes`, never more than the upload itself."
  def size({width, height}, boxes) do
    scale =
      boxes
      |> Enum.map(fn
        {:fit, bw, bh} -> Enum.min([1, bw / width, bh / height])
        {:crop, bw, bh} -> Enum.max([min(bw, width) / width, min(bh, height) / height])
      end)
      |> Enum.max()
      |> min(1)

    {max(round(width * scale), 1), max(round(height * scale), 1)}
  end

  @doc "Adds the `max` version to the `versions` made for the upload of `file`, when it has one. A `max` that could not be made is left out (the upload is not refused for it), and one identical to the default file is not stored twice: it points at it.

  Limit: the sizes are read with `MediaEdit.dimensions/1` (the `Image` library, `vipsheader` or `identify`). When none of them can read the upload, nothing could crop or resize it either, so `max` is the default file at its original size (as for a GIF or an SVG): the ratio limit and the shrink to the largest box do not apply. Install one of those tools to get a `max` of its own."
  def add(definition, %Versions{files: files} = versions, file, scope) do
    media_type = get_in(scope || %{}, [Access.key(:file_info), Access.key(:media_type)])

    cond do
      # the versions of a definition added to a row are made from its `max`
      scope[:skip_max] == true ->
        versions

      not applies?(definition, media_type) ->
        versions

      media_type in @as_default ->
        put_max(versions, same_as_default(files[:default]))

      # no tool reads the size (see `MediaEdit.dimensions/1`), so none could resize or crop either: a re-encoded copy would only be the default stored twice
      unknown_size?(file) and match?(%{path: _}, files[:default]) ->
        put_max(versions, same_as_default(files[:default]))

      true ->
        case make(file, scope) do
          {:ok, %{path: path} = made} ->
            put_max(versions, same_or(definition, made, files[:default], path, file))

          _ ->
            versions
        end
    end
  end

  defp put_max(%Versions{files: files} = versions, {default, max}),
    do: %{versions | files: files |> Map.put(:default, default) |> Map.put(:max, max)}

  defp put_max(%Versions{files: files} = versions, max),
    do: %{versions | files: Map.put(files, :max, max)}

  # the default file has the size `max` has: it is the same image (a crop that cut nothing off, or a resize), so it is stored once and `max` points at it
  # a fit definition's default also gives way to `max` when `max` has fewer than `max_reuse_pixel_factor` times its pixels, as the same format: the file made as `max` is the default then, and the default's own file is removed
  defp same_or(definition, made, %{path: default_path} = default, path, upload) do
    cond do
      same_dimensions?(path, default_path) ->
        if path != default_path, do: File.rm(path)
        same_as_default(default)

      reuse_as_default?(definition, default, path) ->
        # never the upload itself, which a definition that made no change gives as its default
        if default_path != upload.path, do: File.rm(default_path)
        file = %{default | path: path}
        {file, same_as_default(file)}

      true ->
        made
    end
  end

  defp same_or(_definition, made, _, _, _), do: made

  defp reuse_as_default?(definition, %{path: default_path, filename: filename}, path) do
    {_, kind} = List.keyfind(@definitions, definition, 0, {nil, nil})

    with :fit <- kind,
         true <- Path.extname(path) == Path.extname(filename),
         {_, _} = max_size <- MediaEdit.dimensions(path),
         {_, _} = default_size <- MediaEdit.dimensions(default_path) do
      reuse_ratio?(max_size, default_size, reuse_pixel_factor())
    else
      _ -> false
    end
  end

  @doc "Whether `max` has fewer than `factor` times the pixels of the default file."
  def reuse_ratio?({max_width, max_height}, {width, height}, factor),
    do: max_width * max_height < factor * width * height

  @doc "How many times the pixels of a fit definition's default file `max` may have for the default to be `max` (`[:bonfire_files, :max_reuse_pixel_factor]`, 2). An instance setting that applies to uploads made after it is saved: files already stored keep the versions they have. At 1 only an identical size is reused, and a high value stores one larger file where two smaller ones were made, so a small slot downloads more bytes than it needs; for that, keep the factor low (or at 1) and let each definition make its own file. Not checked against the other boxes: any number of 1 or more is accepted."
  def reuse_pixel_factor do
    Config.declare_and_get(
      [
        category: :image_sizes,
        order: 3,
        name: l("Reuse factor of post images"),
        description:
          l(
            "A post image or emoji reuses the largest stored size as its own file when that has fewer than this many times its pixels, so the image is stored once. At 1 only an identical size is reused."
          ),
        scopes: [:instance],
        access: [read: :edit],
        type: :float,
        min: 1
      ],
      [:bonfire_files, :max_reuse_pixel_factor],
      2
    )
  end

  defp same_as_default(%{path: path, filename: filename}),
    do: %{same_as: :default, path: path, filename: filename}

  defp unknown_size?(%{path: path}), do: is_nil(MediaEdit.dimensions(path))
  defp unknown_size?(_), do: false

  defp same_dimensions?(a, b) do
    case MediaEdit.dimensions(a) do
      {_, _} = size -> size == MediaEdit.dimensions(b)
      _ -> false
    end
  end

  defp make(file, scope) do
    version_opts = [
      transform: fn :max, _file -> transform(scope) end,
      tool_available?: &MediaEdit.tool_available?/1,
      timeout: Prepare.version_timeout(Bonfire.Files.ImageUploader)
    ]

    case Entrepot.Versions.process([:max], file, version_opts) do
      {:ok, %{max: made}} ->
        {:ok, made}

      other ->
        debug(other, "no max version made")
        :error
    end
  end

  # a function, as the crop (when the ratio is beyond the limit) and the resize are two transforms of one version
  defp transform(scope) do
    {fn version, file -> run(version, file, scope) end,
     fn _version, made -> made.path |> Path.extname() |> String.trim_leading(".") end}
  end

  defp run(version, %{file_name: filename, path: path} = file, scope) do
    case MediaEdit.dimensions(path) do
      {_, _} = dimensions ->
        limited = limit_ratio(dimensions, max_aspect_ratio())

        with {:ok, cropped} <- crop(version, file, dimensions, limited, scope) do
          {width, height} = size(limited, boxes())
          result = resize(version, cropped, {width, height}, scope)

          # the cropped file is a temp file of ours, unless the resize gave it back as it is
          if cropped != file and match?({:ok, %{path: made}} when made != cropped.path, result),
            do: File.rm(cropped.path)

          result
        end

      _ ->
        # an SVG or any file whose size is not read: sanitised or stripped as an upload of any size would be
        apply_transform(
          version,
          file,
          MediaEdit.image(filename, 10_000, 10_000, scope) || :noaction
        )
    end
  end

  defp crop(_version, file, size, size, _scope), do: {:ok, file}

  defp crop(version, %{file_name: filename} = file, _size, {width, height}, scope),
    do:
      apply_transform(
        version,
        file,
        MediaEdit.banner(filename, width, height, scope) || :noaction
      )

  defp resize(version, %{file_name: filename} = file, {width, height}, scope),
    do:
      apply_transform(version, file, MediaEdit.image(filename, width, height, scope) || :noaction)

  defp apply_transform(version, file, transform),
    do:
      Entrepot.Transform.apply(transform, file, version,
        tool_available?: &MediaEdit.tool_available?/1
      )
end
