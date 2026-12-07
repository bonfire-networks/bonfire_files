# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.TestImages do
  @moduledoc "Images that are built for a test, as no fixture can stay small and declare what they do."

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

    ihdr = <<@side::32, @side::32, 1, 0, 0, 0, 0>>

    IO.iodata_to_binary([
      <<137, 80, 78, 71, 13, 10, 26, 10>>,
      chunk("IHDR", ihdr),
      chunk("IDAT", idat),
      chunk("IEND", <<>>)
    ])
  end

  defp chunk(type, data),
    do: [<<byte_size(data)::32>>, type, data, <<:erlang.crc32([type, data])::32>>]
end
