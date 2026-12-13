# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.EmbeddedMetadata do
  @moduledoc """
  Finds out whether an image file carries any EXIF, XMP or IPTC block. One reader is used: `exiftool` where `Bonfire.Files.MediaEdit.choose_executable/2` finds it (for its EXIF, XMP and IPTC groups only), else the byte scan below, which needs no tool and decompresses nothing, since a block that is there is enough. They are not both run: on every real JPEG, PNG, WebP and GIF fixture the scan finds nothing that `exiftool` misses (the tests record where they differ). Either can be forced off in a test: `Process.put([:bonfire_files, :choose_executable, "exiftool"], false)`, and the same with `"scan"`.

  What the byte scan looks for, by format (the format is the one found in the file's first bytes, not its name):
  - JPEG: an `APP1` segment that starts with `Exif` (EXIF) or an XMP namespace (XMP), and an `APP13` segment that starts with `Photoshop` (IPTC). The segments are walked up to the start of the scan.
  - PNG: an `eXIf` chunk (EXIF), an `iTXt` chunk with the keyword `XML:com.adobe.xmp` (XMP), and a `tEXt`, `zTXt` or `iTXt` chunk with a keyword `Raw profile type exif`, `xmp` or `iptc` (ImageMagick's way of keeping them). All chunks are walked, as a block may follow the image data.
  - WebP: an `EXIF` chunk (EXIF) or an `XMP ` chunk (XMP). WebP has no IPTC block.
  - GIF: an XMP application extension (XMP). GIF has no EXIF or IPTC block.

  Not covered: other types (TIFF, HEIC, AVIF, SVG and the like keep their metadata in structures this does not walk), and metadata held in a comment, an ICC colour profile or a thumbnail. A file of another type, one that is cut short, or one that can't be read is never called clean (see `find/1`).
  """

  # the most segments or chunks walked before giving up: a file made of thousands of empty ones is not called clean
  @max_steps 100_000
  @xmp_namespaces ["http://ns.adobe.com/xap/1.0/", "http://ns.adobe.com/xmp/extension/"]
  @unreadable "an unreadable or unsupported file"
  # the EXIF tags that `Bonfire.Files.MediaEdit.strip_to_file/3` keeps when the setting `strip_author_metadata` is off: the artist and the copyright, and the two tags exiftool writes with them to make the EXIF block valid. With the setting on, none is ignored
  @author_tags ["Artist", "Copyright", "ExifVersion", "YCbCrPositioning"]

  @doc """
  The kind of block the image at `path` carries (`"EXIF"`, `"XMP"` or `"IPTC"`: the first found), or `nil` if it has none.

  Limits: with no `exiftool` installed the scan reads JPEG, PNG, WebP and GIF only (`exiftool` reads more types, and finds nothing the scan finds, except the made-up blocks of some synthetic test PNGs). With `exiftool`, a failure of the tool gives the description too. For any other type the scan can't read, a file cut short in the middle of a segment or chunk, a missing file or a path that can't be read, it returns a description of why it could not tell (a text that is not one of the three kinds), never `nil`, so a caller that keeps a file only when this returns `nil` keeps nothing it did not read. For a location only, use `Bonfire.Files.LocationMetadata.find/1`, which also reads other types with the tools of the system.
  """
  def find(path) when is_binary(path) do
    case Bonfire.Files.MediaEdit.choose_executable(:embedded, "exiftool") do
      exe when is_binary(exe) -> exiftool(exe, path)
      _ -> find_in_bytes(path)
    end
  end

  def find(_), do: @unreadable

  # With the setting `strip_author_metadata` off, a file whose only EXIF tags are the author ones (`@author_tags`) has none. `exiftool` lists the tags of the EXIF, XMP and IPTC groups only (not the colour profile, the JFIF header or the file's own tags); a line of one is a hit. It reads more formats than the scan does, and compressed blocks. A failure of the tool (a file it can't read, a timeout) is never called clean.
  defp exiftool(exe, path) do
    case Bonfire.Files.ExCmdRunner.run(
           exe,
           ["-G0", "-s", "-exif:all", "-xmp:all", "-iptc:all", path],
           timeout: to_timeout(second: 10),
           error_lines: :infinity
         ) do
      {:ok, out} ->
        ignored = if Bonfire.Files.MediaEdit.strip_author_metadata?(), do: [], else: @author_tags

        ~r/^\[(EXIF|XMP|IPTC)\]\s+(\S+)/m
        |> Regex.scan(out)
        |> Enum.find_value(fn [_, group, tag] ->
          if not (group == "EXIF" and tag in ignored), do: group
        end)

      _ ->
        @unreadable
    end
  rescue
    _ -> @unreadable
  end

  # the scan runs unless a test forces it off with `Process.put([:bonfire_files, :choose_executable, "scan"], false)`, as for `Bonfire.Files.LocationMetadata`
  defp find_in_bytes(path) do
    if ProcessTree.get([:bonfire_files, :choose_executable, "scan"]) != false do
      case File.open(path, [:read, :binary, :raw], &scan/1) do
        {:ok, result} -> result
        _ -> @unreadable
      end
    end
  rescue
    _ -> @unreadable
  end

  defp scan(io) do
    case :file.pread(io, 0, 12) do
      {:ok, <<0xFF, 0xD8, _::binary>>} -> jpeg(io, 2, @max_steps)
      {:ok, <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>>} -> png(io, 8, @max_steps)
      {:ok, <<"RIFF", _::32, "WEBP">>} -> webp(io, 12, @max_steps)
      {:ok, <<"GIF8", _::binary>>} -> gif(io)
      _ -> @unreadable
    end
  end

  # JPEG

  defp jpeg(_io, _pos, 0), do: @unreadable

  defp jpeg(io, pos, steps) do
    case :file.pread(io, pos, 4) do
      {:ok, <<0xFF, 0xFF, _::binary>>} ->
        jpeg(io, pos + 1, steps - 1)

      # the start of the scan or the end of the image: the headers are over, and nothing was found
      {:ok, <<0xFF, marker, _::binary>>} when marker in [0xD9, 0xDA] ->
        nil

      {:ok, <<0xFF, marker, _::binary>>} when marker in 0xD0..0xD8 or marker in [0x00, 0x01] ->
        jpeg(io, pos + 2, steps - 1)

      {:ok, <<0xFF, marker, length::16>>} when length >= 2 ->
        case jpeg_kind(io, marker, pos + 4, length - 2) do
          nil -> jpeg(io, pos + 2 + length, steps - 1)
          kind -> kind
        end

      _ ->
        @unreadable
    end
  end

  defp jpeg_kind(io, 0xE1, pos, length) do
    case :file.pread(io, pos, min(length, 32)) do
      {:ok, <<"Exif", _::binary>>} -> "EXIF"
      {:ok, data} -> if starts_with_any?(data, @xmp_namespaces), do: "XMP"
      _ -> nil
    end
  end

  defp jpeg_kind(io, 0xED, pos, length) do
    case :file.pread(io, pos, min(length, 9)) do
      {:ok, "Photoshop"} -> "IPTC"
      _ -> nil
    end
  end

  defp jpeg_kind(_io, _marker, _pos, _length), do: nil

  defp starts_with_any?(data, prefixes), do: Enum.any?(prefixes, &String.starts_with?(data, &1))

  # PNG

  defp png(_io, _pos, 0), do: @unreadable

  defp png(io, pos, steps) do
    case :file.pread(io, pos, 8) do
      {:ok, <<_length::32, "IEND">>} ->
        nil

      {:ok, <<length::32, type::binary-size(4)>>} ->
        case png_kind(io, type, pos + 8, length) do
          nil -> png(io, pos + 12 + length, steps - 1)
          kind -> kind
        end

      _ ->
        @unreadable
    end
  end

  defp png_kind(_io, "eXIf", _pos, _length), do: "EXIF"

  defp png_kind(io, type, pos, length) when type in ["iTXt", "tEXt", "zTXt"] do
    with {:ok, data} <- :file.pread(io, pos, min(length, 40)),
         [keyword | _] <- :binary.split(data, <<0>>) do
      case keyword do
        "XML:com.adobe.xmp" -> "XMP"
        "Raw profile type exif" -> "EXIF"
        "Raw profile type APP1" -> "EXIF"
        "Raw profile type xmp" -> "XMP"
        "Raw profile type iptc" -> "IPTC"
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp png_kind(_io, _type, _pos, _length), do: nil

  # WebP

  defp webp(_io, _pos, 0), do: @unreadable

  defp webp(io, pos, steps) do
    case :file.pread(io, pos, 8) do
      {:ok, <<"EXIF", _::32-little>>} ->
        "EXIF"

      {:ok, <<"XMP ", _::32-little>>} ->
        "XMP"

      {:ok, <<_type::binary-size(4), size::32-little>>} ->
        webp(io, pos + 8 + size + Bitwise.band(size, 1), steps - 1)

      # the end of the file, on a chunk boundary
      :eof ->
        nil

      _ ->
        @unreadable
    end
  end

  # GIF

  # the header, the logical screen (width, height, flags, background, aspect ratio) and the global colour table if there is one, then the blocks
  defp gif(io) do
    case :file.pread(io, 10, 1) do
      {:ok, <<global::1, _::3, _::1, size::3>>} ->
        table = if global == 1, do: 3 * Bitwise.bsl(1, size + 1), else: 0
        gif_blocks(io, 13 + table, @max_steps)

      _ ->
        @unreadable
    end
  end

  defp gif_blocks(_io, _pos, 0), do: @unreadable

  defp gif_blocks(io, pos, steps) do
    case :file.pread(io, pos, 1) do
      {:ok, <<0x3B>>} ->
        nil

      # an extension: the application ones tell XMP; any other is skipped with its sub-blocks
      {:ok, <<0x21>>} ->
        case :file.pread(io, pos + 1, 13) do
          {:ok, <<0xFF, 11, "XMP DataXMP">>} ->
            "XMP"

          {:ok, <<_label, _::binary>>} ->
            with_next(io, pos + 2, steps, &gif_blocks/3)

          _ ->
            @unreadable
        end

      # an image: its descriptor (9 bytes, with the flags of a local colour table), the table, the code size, then the data
      {:ok, <<0x2C>>} ->
        case :file.pread(io, pos + 9, 1) do
          {:ok, <<local::1, _::4, size::3>>} ->
            table = if local == 1, do: 3 * Bitwise.bsl(1, size + 1), else: 0
            with_next(io, pos + 10 + table + 1, steps, &gif_blocks/3)

          _ ->
            @unreadable
        end

      _ ->
        @unreadable
    end
  end

  # skips the sub-blocks from `pos` (each starts with its length, and a length of 0 ends them), then carries on
  defp with_next(io, pos, steps, next) do
    case skip_sub_blocks(io, pos, @max_steps) do
      {:ok, after_pos} -> next.(io, after_pos, steps - 1)
      :error -> @unreadable
    end
  end

  defp skip_sub_blocks(_io, _pos, 0), do: :error

  defp skip_sub_blocks(io, pos, steps) do
    case :file.pread(io, pos, 1) do
      {:ok, <<0>>} -> {:ok, pos + 1}
      {:ok, <<length>>} -> skip_sub_blocks(io, pos + 1 + length, steps - 1)
      _ -> :error
    end
  end
end
