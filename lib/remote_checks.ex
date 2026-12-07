defmodule Bonfire.Files.RemoteChecks do
  @moduledoc """
  Checks on a file fetched from a URL that run before the whole file is downloaded, so a refused file costs a few headers or one chunk of bandwidth instead of the whole body.

  The checks cannot be trusted alone, as a server can say anything in its headers, so the same checks run again on the whole file once it is downloaded. These ones save bandwidth and time.

  A definition is a `Bonfire.Files.Definition` module (its `allowed_media_types/0` and `max_file_size/0` apply). With `nil`, no definition was given and the one that applies is chosen after the download from the type found in the bytes (see `Bonfire.Files.definition_module/2`), so the types and the largest size of all of them apply until then.
  """
  use Bonfire.Common.Config

  alias Bonfire.Files
  alias Bonfire.Files.{DocumentUploader, ImageUploader, MediaEdit, MimeTypes, VideoUploader}

  @fallback_content_types [
    nil,
    "application/octet-stream",
    "binary/octet-stream",
    "application/unknown",
    "text/plain"
  ]

  @doc """
  Checks the status and headers of a response against a definition. Returns:

  - `:ok`: the Content-Type is one the definition allows
  - `:sniff`: the Content-Type is a fallback one (one that a misconfigured server sends for any file, see the `:remote_fallback_content_types` config) and the first bytes of the body must tell
  - `{:error, reason}`: `{:unexpected_status, status}` for a status other than 200, or the refusals of `Bonfire.Files.file_type_not_allowed/1` and `Bonfire.Files.file_too_large/1`

  The type is compared after its parameters are removed and its case lowered, and after the aliases that servers send (`image/jpg`, `audio/wave`…) are mapped to the type they are an alias of.
  """
  def check_headers(status, headers, definition)

  def check_headers(200, headers, definition) do
    with :ok <- check_declared_size(headers, max_file_size(definition)) do
      check_type(content_type(headers), allowed_media_types(definition))
    end
  end

  def check_headers(status, _headers, _definition), do: {:error, {:unexpected_status, status}}

  @doc """
  Checks the first bytes of a file being downloaded, written to `path`, the way the whole file is checked once it is downloaded: its type against the definition's (or, with `nil`, the definition is chosen from the type, see `Bonfire.Files.definition_module/2`), and for an image the pixels it declares and, for an image definition, the size of an animated PNG against the box.

  Returns `{:ok, definition}` (the one given, or the one chosen, `nil` when none was given and the bytes cannot say) or `{:error, reason}`. A head that cannot be read (too short, or the detector failed) is no verdict and not a refusal: the checks on the whole file decide.
  """
  def sniff(path, definition) do
    with {:ok, info} <- head_info(path),
         {:ok, definition} <- pick_definition(definition, info),
         :ok <- check_image_head(definition, info, path) do
      {:ok, definition}
    else
      :no_verdict -> {:ok, definition}
      {:error, _} = refusal -> refusal
    end
  end

  defp head_info(path) do
    with {:ok, %{size: size}} when size > 0 <- File.stat(path),
         true <- Code.ensure_loaded?(TwinkleStar),
         {:ok, %{media_type: type} = info} when is_binary(type) <- TwinkleStar.from_filepath(path) do
      {:ok,
       info
       |> Map.put(:media_type, MimeTypes.normalize_type(type))
       |> MimeTypes.put_heif_type(path)}
    else
      _ -> :no_verdict
    end
  end

  defp pick_definition(nil, info) do
    case Files.definition_module(nil, info) do
      {:error, _} = refusal -> refusal
      definition -> {:ok, definition}
    end
  end

  defp pick_definition(definition, %{media_type: type}) do
    case check_type(type, definition.allowed_media_types()) do
      :ok -> {:ok, definition}
      _ -> {:error, Files.file_type_not_allowed(type)}
    end
  end

  defp check_image_head(definition, %{media_type: "image/" <> _} = info, path) do
    with :ok <- Files.check_pixel_cap(info, path), do: check_apng(definition, path)
  end

  defp check_image_head(_definition, _info, _path), do: :ok

  # only the image definition stores an animated PNG as it is, and refuses one over its box
  defp check_apng(ImageUploader, path) do
    case MediaEdit.apng_transform(path, ImageUploader.max_width(), ImageUploader.max_height()) do
      refusal when is_function(refusal, 2) -> refusal.(:default, nil)
      _ -> :ok
    end
  end

  defp check_apng(_definition, _path), do: :ok

  @doc "The `Accept` header of a fetch for this definition: the types it allows, or `*/*` for a definition that allows every type. With `nil`, the types of all the definitions."
  def accept_header(definition) do
    case allowed_media_types(definition) do
      :all -> "*/*"
      types -> Enum.join(types, ", ")
    end
  end

  @doc "The media types a fetch for this definition accepts: its own, or those of all the definitions when it is `nil`."
  def allowed_media_types(nil) do
    Enum.uniq(
      ImageUploader.allowed_media_types() ++
        VideoUploader.allowed_media_types() ++ Files.all_allowed_media_types()
    )
  end

  def allowed_media_types(definition), do: definition.allowed_media_types()

  @doc "The size over which a fetch for this definition is refused: its own, or the largest of all the definitions when it is `nil`."
  def max_file_size(nil) do
    Enum.max([
      ImageUploader.max_file_size(),
      VideoUploader.max_file_size(),
      DocumentUploader.max_file_size()
    ])
  end

  def max_file_size(definition), do: definition.max_file_size()

  # header names are compared in lower case, as the case a server sends is not fixed
  defp header(headers, name),
    do: Enum.find_value(headers, fn {key, value} -> String.downcase(key) == name && value end)

  @doc "Refuses a size declared over `max` bytes (a number, or `:all` for no limit): a number, as an attachment declares its size, or the response headers' `content-length`. A length that is missing or is not a number passes: the size counted as the body arrives is the real limit."
  def check_declared_size(size, max) when is_number(size) and is_number(max) do
    if size > max, do: {:error, Files.file_too_large(max)}, else: :ok
  end

  def check_declared_size(headers, max) when is_list(headers) and is_number(max) do
    with value when is_binary(value) <- header(headers, "content-length"),
         {length, _} when length > max <- Integer.parse(value) do
      {:error, Files.file_too_large(max)}
    else
      _ -> :ok
    end
  end

  def check_declared_size(_headers, _max), do: :ok

  defp content_type(headers) do
    with value when is_binary(value) <- header(headers, "content-type"),
         type when type != "" <-
           value |> String.split(";") |> hd() |> String.trim() |> String.downcase() do
      MimeTypes.normalize_type(type)
    else
      _ -> nil
    end
  end

  defp check_type(_type, :all), do: :ok

  defp check_type(type, allowed) do
    cond do
      type in allowed ->
        :ok

      type in Config.get(
        [:bonfire_files, :remote_fallback_content_types],
        @fallback_content_types
      ) ->
        :sniff

      true ->
        {:error, Files.file_type_not_allowed(type)}
    end
  end
end
