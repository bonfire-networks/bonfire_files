# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.TestImages do
  @moduledoc """
  Images that are built for a test, with no image library or tool, as no fixture can stay small and declare what they do.

  This module is in the `test/support` of `bonfire_files`, which is compiled only when the test run includes `bonfire_files` tests. Tests in other extensions use the fixture files of `Bonfire.Files.Simulation` instead.
  """

  @side 30_000

  @doc "A valid 1-bit grayscale PNG of #{@side} x #{@side} pixels, all black: about 110 KB of file for 900 million pixels. Its `IHDR`, which declares the size, is in the first bytes."
  def huge_png do
    row = <<0, 0::size(@side)>>
    z = :zlib.open()
    :ok = :zlib.deflateInit(z, 9)

    data =
      for _ <- 1..div(@side, 100), reduce: [] do
        acc -> [acc, :zlib.deflate(z, List.duplicate(row, 100))]
      end

    idat = IO.iodata_to_binary([data, :zlib.deflate(z, [], :finish)])
    :ok = :zlib.deflateEnd(z)
    :zlib.close(z)

    # bit depth 1, colour type 0 (grayscale)
    png(@side, @side, 1, 0, idat)
  end

  @doc """
  The bytes of a valid PNG of `width` x `height` pixels, all of one colour.

  Options:
  - `color`: an `{r, g, b}` tuple of 0 to 255 values (default `{10, 120, 200}`). Two calls with the same size and colour give the same bytes, so give each call a different colour when a test needs distinct files (for example, to avoid upload deduplication by hash).

  - `chunks`: a list of `{type, data}` extra chunks (for example `{"eXIf", bytes}` or `{"tEXt", "Comment\\0hi"}`), written between the header and the image data, with their CRC. Nothing checks that the data is valid for the type.

  Limits: one colour only, 8-bit RGB, no alpha, no metadata (so no EXIF or GPS data) unless `chunks` adds some, and not animated. For an image with several colours, use a fixture file of `Bonfire.Files.Simulation`. The whole image is compressed in memory in one call, so a very large size costs memory and time.
  """
  def solid_png(width, height, opts \\ [])
      when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    {r, g, b} = opts[:color] || {10, 120, 200}
    extra = for {type, data} <- opts[:chunks] || [], do: chunk(type, data)

    # filter byte 0 (none) then one RGB triple per pixel: the same row repeated, so the iodata holds one binary
    row = [0 | List.duplicate(<<r, g, b>>, width)] |> IO.iodata_to_binary()

    # bit depth 8, colour type 2 (RGB)
    png(width, height, 8, 2, :zlib.compress(List.duplicate(row, height)), extra)
  end

  @doc """
  Writes `solid_png/3` to a new file in the system temporary directory, and returns its path, which ends in `.png`. Each call gives a new file.

  The caller removes the file, for example with `on_exit(fn -> File.rm(path) end)`. Takes the same options as `solid_png/3`, with the same limits.
  """
  def solid_png!(width, height, opts \\ []) do
    path = Path.join(System.tmp_dir!(), "solid_#{System.unique_integer([:positive])}.png")
    File.write!(path, solid_png(width, height, opts))
    path
  end

  # a PNG from its compressed pixel data (`idat`): signature, header, data and end chunks
  defp png(width, height, bit_depth, color_type, idat, extra \\ []) do
    # the last three bytes: compression method, filter method and interlace method, all 0 (deflate, adaptive filtering, no interlacing)
    ihdr = <<width::32, height::32, bit_depth, color_type, 0, 0, 0>>

    IO.iodata_to_binary([
      <<137, 80, 78, 71, 13, 10, 26, 10>>,
      chunk("IHDR", ihdr),
      extra,
      chunk("IDAT", idat),
      chunk("IEND", <<>>)
    ])
  end

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
end
