# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ImageHeader do
  @moduledoc """
  Reads the pixel size an image file declares, from its header bytes, with no tool and no decoding: a PNG (`IHDR`), a JPEG (the first start-of-frame marker, baseline or progressive), a WebP (`VP8 `, `VP8L` or `VP8X`) and a GIF (the logical screen).

  This is the reader of last resort (it is the last fallback of `Bonfire.Files.MediaEdit.dimensions/1`): it trusts what the file declares, and never checks that the pixel data fits it. That is enough to cap the pixels of an upload, or to compare a size with a box, but a decoder can still refuse a file whose header lies. Prefer `Bonfire.Files.MediaEdit.dimensions/1` where a tool or the `Image` library may be there: it uses this module only when they can't read the file.
  """

  # the most segments or chunks walked before giving up, so a file made of thousands of empty ones can't keep the reader busy
  @max_steps 4096

  @doc """
  The `{width, height}` the file at `path` declares, or `nil` when it isn't a PNG, JPEG, WebP or GIF, its header is cut short, or it can't be read.

  Reads a few bytes at a time from the start of the file (a JPEG with large `APPn` segments is walked segment by segment, without reading them). Takes a path only: not a binary of image bytes, a stream, or a file of another type (TIFF, HEIC, AVIF and SVG are not read: for those, use `Bonfire.Files.MediaEdit.dimensions/1` with a tool installed). A size of 0 in either side is `nil`.
  """
  def size(path) when is_binary(path) do
    case File.open(path, [:read, :binary, :raw], &read_size/1) do
      {:ok, {width, height}} when width > 0 and height > 0 -> {width, height}
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def size(_), do: nil

  @doc """
  The `{width, height}` that the bytes of an image declare (eg. a fetched icon held in memory), read as `size/1` reads a file, with the same types and limits. `nil` when they aren't a PNG, JPEG, WebP or GIF, or the header is cut short.

  The bytes are read in memory, with no temp file. For an image on disk, use `size/1`, which reads only the first bytes of the file rather than the whole file.
  """
  def size_of_bytes(bytes) when is_binary(bytes) do
    with {:ok, io} <- :file.open(bytes, [:ram, :binary, :read]) do
      try do
        case read_size(io) do
          {width, height} when width > 0 and height > 0 -> {width, height}
          _ -> nil
        end
      after
        :file.close(io)
      end
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def size_of_bytes(_), do: nil

  @doc """
  Whether the file at `path` ends where its format says it does: a PNG with its `IEND` chunk last, a JPEG with its end marker (`FFD9`, allowing zero bytes of padding after it), a WebP whose RIFF size is the size of the file minus its 8 header bytes.

  This catches a file cut short (an interrupted upload, a truncated download), which has a sound header and so still gives a size. It cannot find damage in the middle of the data: for that, decode the file (`Bonfire.Files.MediaEdit` with a tool installed). A file of another type (GIF, AVIF, HEIC, TIFF, SVG, or text that is no image) is not judged and gives `true`; a file that can't be read gives `false`. Takes a path only. A JPEG or WebP with other data appended after its end is not complete by this check.
  """
  def complete?(path) when is_binary(path) do
    case File.open(path, [:read, :binary, :raw], &check_end(&1, path)) do
      {:ok, result} -> result
      _ -> false
    end
  rescue
    _ -> false
  end

  def complete?(_), do: false

  defp check_end(io, path) do
    with {:ok, %{size: total}} <- File.stat(path),
         {:ok, head} <- :file.pread(io, 0, 12) do
      case head do
        <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>> ->
          total >= 12 and
            match?({:ok, <<0, 0, 0, 0, "IEND", _crc::32>>}, :file.pread(io, total - 12, 12))

        <<0xFF, 0xD8, _::binary>> ->
          jpeg_ends?(io, total)

        <<"RIFF", riff_size::32-little, "WEBP">> ->
          riff_size + 8 == total

        _ ->
          true
      end
    else
      _ -> false
    end
  end

  # the end marker is the last two bytes, with any zero padding after it skipped (up to a few bytes)
  defp jpeg_ends?(io, total) do
    tail_size = min(total, 16)

    case :file.pread(io, total - tail_size, tail_size) do
      {:ok, tail} -> tail |> String.trim_trailing(<<0>>) |> String.ends_with?(<<0xFF, 0xD9>>)
      _ -> false
    end
  end

  defp read_size(io) do
    case :file.pread(io, 0, 12) do
      {:ok, <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>} -> png(io)
      {:ok, <<0xFF, 0xD8, _::binary>>} -> jpeg(io, 2, @max_steps)
      {:ok, <<"GIF8", _::binary>>} -> gif(io)
      {:ok, <<"RIFF", _::32, "WEBP">>} -> webp(io, 12, @max_steps)
      _ -> nil
    end
  end

  defp png(io) do
    case :file.pread(io, 12, 12) do
      {:ok, <<"IHDR", width::32, height::32>>} -> {width, height}
      _ -> nil
    end
  end

  defp gif(io) do
    case :file.pread(io, 6, 4) do
      {:ok, <<width::16-little, height::16-little>>} -> {width, height}
      _ -> nil
    end
  end

  defp jpeg(_io, _pos, 0), do: nil

  defp jpeg(io, pos, steps) do
    case :file.pread(io, pos, 4) do
      # fill bytes before a marker
      {:ok, <<0xFF, 0xFF, _::binary>>} ->
        jpeg(io, pos + 1, steps - 1)

      # the end of the image, or the start of the scan: no frame header came before
      {:ok, <<0xFF, marker, _::binary>>} when marker in [0xD9, 0xDA] ->
        nil

      # start of frame: baseline, extended, progressive, lossless and the arithmetic coded ones (not DHT, JPG or DAC)
      {:ok, <<0xFF, marker, _::16>>}
      when marker in 0xC0..0xCF and marker not in [0xC4, 0xC8, 0xCC] ->
        case :file.pread(io, pos + 5, 4) do
          {:ok, <<height::16, width::16>>} -> {width, height}
          _ -> nil
        end

      # markers with no length: the restart markers, TEM and a stray 0
      {:ok, <<0xFF, marker, _::binary>>} when marker in 0xD0..0xD8 or marker in [0x00, 0x01] ->
        jpeg(io, pos + 2, steps - 1)

      {:ok, <<0xFF, _marker, length::16>>} when length >= 2 ->
        jpeg(io, pos + 2 + length, steps - 1)

      _ ->
        nil
    end
  end

  defp webp(_io, _pos, 0), do: nil

  defp webp(io, pos, steps) do
    case :file.pread(io, pos, 8) do
      {:ok, <<"VP8X", _::32-little>>} ->
        case :file.pread(io, pos + 8, 10) do
          {:ok, <<_flags::32, width::24-little, height::24-little>>} -> {width + 1, height + 1}
          _ -> nil
        end

      {:ok, <<"VP8L", _::32-little>>} ->
        case :file.pread(io, pos + 8, 5) do
          {:ok, <<0x2F, bits::32-little>>} ->
            {Bitwise.band(bits, 0x3FFF) + 1, Bitwise.band(Bitwise.bsr(bits, 14), 0x3FFF) + 1}

          _ ->
            nil
        end

      {:ok, <<"VP8 ", _::32-little>>} ->
        case :file.pread(io, pos + 8, 10) do
          {:ok, <<_tag::24, 0x9D, 0x01, 0x2A, width::16-little, height::16-little>>} ->
            {Bitwise.band(width, 0x3FFF), Bitwise.band(height, 0x3FFF)}

          _ ->
            nil
        end

      # another chunk (eg. the colour profile or an animation header): chunks are padded to an even size
      {:ok, <<_type::binary-size(4), size::32-little>>} ->
        webp(io, pos + 8 + size + Bitwise.band(size, 1), steps - 1)

      _ ->
        nil
    end
  end
end
