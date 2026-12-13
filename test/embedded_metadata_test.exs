# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.EmbeddedMetadataTest do
  @moduledoc """
  `Bonfire.Files.EmbeddedMetadata.find/1` finds an EXIF, XMP or IPTC block in a JPEG, PNG, WebP or GIF, with `exiftool` and from the bytes. The files are built here byte by byte (one block each), so each kind is proved on its own, and a few fixture files stand for real ones. The tests of each format turn `exiftool` off, so they prove the byte scan; the last group runs both readers.
  """
  use ExUnit.Case, async: true
  @moduletag :backend

  alias Bonfire.Files.EmbeddedMetadata
  alias Bonfire.Files.TestImages

  @fixtures Path.expand("fixtures", __DIR__)
  @exif_payload "Exif\0\0MM\0*\0\0\0\b\0\0"
  @xmp_payload "http://ns.adobe.com/xap/1.0/\0<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>"

  # {name, the blocks the file holds, what `find/1` names}
  @jpeg_blocks [
    {"EXIF", :exif, "EXIF"},
    {"XMP", :xmp, "XMP"},
    {"IPTC", :iptc, "IPTC"}
  ]
  @png_blocks [
    {"EXIF (eXIf chunk)", :exif, "EXIF"},
    {"XMP (iTXt chunk)", :xmp, "XMP"},
    {"IPTC (raw profile text chunk)", :iptc, "IPTC"},
    {"EXIF after the image data", :exif_late, "EXIF"}
  ]
  @webp_blocks [
    {"EXIF", :exif, "EXIF"},
    {"XMP", :xmp, "XMP"}
  ]

  # the byte scan on its own
  defp scan_only(_context) do
    Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
    :ok
  end

  describe "a JPEG" do
    setup :scan_only

    for {name, kind, found} <- @jpeg_blocks do
      test "with #{name} is found" do
        assert EmbeddedMetadata.find(write(jpeg(unquote(kind)))) =~ unquote(found)
      end
    end

    test "with only a JFIF header and a comment is clean" do
      assert nil == EmbeddedMetadata.find(write(jpeg(:none)))
    end

    test "a fixture with EXIF is found" do
      assert EmbeddedMetadata.find(Path.join(@fixtures, "tn_150.jpg")) =~ "EXIF"
      assert EmbeddedMetadata.find(Path.join(@fixtures, "gps/clean.jpg")) =~ "EXIF"
    end

    test "a progressive JPEG with nothing is clean" do
      assert nil == EmbeddedMetadata.find(Path.join(@fixtures, "sizes/progressive_41x29.jpg"))
    end
  end

  describe "a PNG" do
    setup :scan_only

    for {name, kind, found} <- @png_blocks do
      test "with #{name} is found" do
        assert EmbeddedMetadata.find(write(png(unquote(kind)))) =~ unquote(found)
      end
    end

    test "with only a plain text chunk is clean" do
      assert nil == EmbeddedMetadata.find(write(png(:text)))
    end

    test "made by `TestImages.solid_png/3` (no metadata) is clean" do
      assert nil == EmbeddedMetadata.find(write(TestImages.solid_png(8, 8)))
    end

    test "a fixture with a compressed XMP packet is found, one with nothing is clean" do
      assert EmbeddedMetadata.find(Path.join(@fixtures, "gps/gps_compressed_xmp.png")) =~ "XMP"
      assert nil == EmbeddedMetadata.find(Path.join(@fixtures, "gps/clean.png"))
    end
  end

  describe "a WebP" do
    setup :scan_only

    for {name, kind, found} <- @webp_blocks do
      test "with #{name} is found" do
        assert EmbeddedMetadata.find(write(webp(unquote(kind)))) =~ unquote(found)
      end
    end

    test "with only an image chunk is clean" do
      assert nil == EmbeddedMetadata.find(write(webp(:none)))
      assert nil == EmbeddedMetadata.find(Path.join(@fixtures, "gps/clean.webp"))
      assert nil == EmbeddedMetadata.find(Path.join(@fixtures, "sizes/lossless_37x23.webp"))
    end
  end

  describe "a GIF" do
    setup :scan_only

    test "with an XMP application extension is found" do
      assert EmbeddedMetadata.find(write(gif(:xmp))) =~ "XMP"
    end

    test "with only a loop extension is clean" do
      assert nil == EmbeddedMetadata.find(write(gif(:loop)))
      assert nil == EmbeddedMetadata.find(Path.join(@fixtures, "gps/clean.gif"))
    end
  end

  describe "a file that can't be read as an image" do
    setup :scan_only

    test "is never called clean: a cut file, a text file and a missing file name a reason" do
      cut = write(binary_part(jpeg(:exif), 0, 12))
      assert is_binary(EmbeddedMetadata.find(cut))
      assert is_binary(EmbeddedMetadata.find(Path.join(@fixtures, "text.txt")))
      assert is_binary(EmbeddedMetadata.find("/no/such/file.jpg"))
    end
  end

  describe "exiftool and the byte scan, one after the other" do
    @kinds ["EXIF", "XMP", "IPTC"]
    # the EXIF of `tn_150.jpg` as the bare TIFF block that a PNG holds
    @exif_blob (fn ->
                  jpeg = File.read!(Path.expand("fixtures/tn_150.jpg", __DIR__))
                  {pos, _} = :binary.match(jpeg, "Exif\0\0")
                  <<_::binary-size(pos - 2), length::16, _::binary>> = jpeg
                  binary_part(jpeg, pos + 6, length - 8)
                end).()

    # the PNGs `TestImages.solid_png/3` makes with a block, one per way the scan looks for one
    @png_cases [
      {"eXIf", [{"eXIf", @exif_blob}]},
      {"iTXt XMP",
       [{"iTXt", "XML:com.adobe.xmp\0\0\0\0\0<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>"}]},
      {"raw profile iptc", [{"tEXt", "Raw profile type iptc\0\nfake\n"}]},
      {"raw profile exif", [{"tEXt", "Raw profile type exif\0\nfake\n"}]},
      {"plain tEXt", [{"tEXt", "Comment\0hello"}]},
      {"zTXt", [{"zTXt", "Comment\0\0" <> :zlib.compress("hello")}]},
      {"nothing", []}
    ]

    defp only(reader, path) do
      other = if reader == :exiftool, do: "scan", else: "exiftool"
      Process.put([:bonfire_files, :choose_executable, other], false)
      result = EmbeddedMetadata.find(path)
      Process.delete([:bonfire_files, :choose_executable, other])
      result in @kinds
    end

    # `find/1` uses one reader: exiftool when installed, the scan only when it isn't
    test "find/1 asks exiftool when it is installed, and the scan only when it isn't" do
      avif = Path.join(@fixtures, "formats/gps.avif")

      synthetic =
        write(
          TestImages.solid_png(8, 8,
            chunks: [
              {"iTXt", "XML:com.adobe.xmp\0\0\0\0\0<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"/>"}
            ]
          )
        )

      # exiftool reads an AVIF, which the scan can't, and finds nothing in the made-up XMP chunk, which the scan calls a block
      Process.delete([:bonfire_files, :choose_executable, "exiftool"])
      assert EmbeddedMetadata.find(avif) in @kinds
      assert nil == EmbeddedMetadata.find(synthetic)

      Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
      refute EmbeddedMetadata.find(avif) in @kinds
      assert "XMP" == EmbeddedMetadata.find(synthetic)
    end

    defp disagreements_of(rows), do: for({_, e, s} = row <- rows, e != s, do: row)

    test "every image fixture and PNG with chunks: where the two readers disagree is recorded" do
      fixtures =
        Path.wildcard(Path.join(@fixtures, "**/*.{png,jpg,jpeg,gif,webp,avif,heic,tiff,svg}"))

      pngs =
        for {name, chunks} <- @png_cases do
          {"solid_png chunks: #{name}", write(TestImages.solid_png(8, 8, chunks: chunks))}
        end

      rows =
        for {name, path} <- Enum.map(fixtures, &{Path.relative_to(&1, @fixtures), &1}) ++ pngs do
          {name, only(:exiftool, path), only(:scan, path)}
        end

      disagreements = for {name, e, s} <- rows, e != s, do: {name, e, s}

      IO.puts(
        "\nEMBEDDED READERS: #{length(rows)} files, #{length(disagreements)} disagree (name, exiftool, scan): #{inspect(disagreements, pretty: true, limit: :infinity)}\n"
      )

      assert length(rows) > 30
      # the readers agree on what the strip tests rely on
      for name <- [
            "tn_150.jpg",
            "sizes/icc_exif.jpg",
            "sizes/icc_exif.png",
            "sizes/icc_exif.webp",
            "gps/gps.png"
          ] do
        assert {_, true, true} = List.keyfind(rows, name, 0)
      end

      # on the real JPEG, PNG, WebP and GIF fixtures the scan never finds a block that exiftool misses
      assert [] ==
               for(
                 {name, false, true} <- disagreements_of(rows),
                 not String.starts_with?(name, "solid_png"),
                 do: name
               )
    end
  end

  # the files

  defp jpeg(kind) do
    jfif = segment(0xE0, "JFIF\0\1\1\0\0\1\0\1\0\0")

    block =
      case kind do
        :exif -> segment(0xE1, @exif_payload)
        :xmp -> segment(0xE1, @xmp_payload)
        :iptc -> segment(0xED, "Photoshop 3.0\0" <> "8BIM\4\4\0\0\0\0\0\0")
        :none -> segment(0xFE, "just a comment")
      end

    # a start of frame (8-bit, 1 x 1, one component) and the start of the scan, which ends the headers
    sof = segment(0xC0, <<8, 1::16, 1::16, 1, 1, 0x11, 0>>)
    sos = segment(0xDA, <<1, 1, 0, 0, 63, 0>>)
    IO.iodata_to_binary([<<0xFF, 0xD8>>, jfif, block, sof, sos, <<0, 0xFF, 0xD9>>])
  end

  defp segment(marker, payload), do: <<0xFF, marker, byte_size(payload) + 2::16>> <> payload

  # `solid_png/3` with one chunk added after its header (or just before its end chunk)
  defp png(kind) do
    base = TestImages.solid_png(4, 4)
    {head, rest} = :erlang.split_binary(base, 8 + 25)
    {data, iend} = :erlang.split_binary(rest, byte_size(rest) - 12)

    case kind do
      :exif -> head <> chunk("eXIf", @exif_payload) <> data <> iend
      :exif_late -> head <> data <> chunk("eXIf", @exif_payload) <> iend
      :xmp -> head <> chunk("iTXt", "XML:com.adobe.xmp\0\0\0\0\0<x:xmpmeta/>") <> data <> iend
      :iptc -> head <> chunk("tEXt", "Raw profile type iptc\0\nfake\n") <> data <> iend
      :text -> head <> chunk("tEXt", "Comment\0hello") <> data <> iend
    end
  end

  defp chunk(type, data),
    do: <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32([type, data])::32>>

  defp webp(kind) do
    # a lossy image chunk of a 1 x 1 image
    image = riff_chunk("VP8 ", <<0x50, 0x00, 0x00, 0x9D, 0x01, 0x2A, 1::16-little, 1::16-little>>)

    extra =
      case kind do
        :exif -> riff_chunk("EXIF", @exif_payload)
        :xmp -> riff_chunk("XMP ", "<x:xmpmeta/>")
        :none -> <<>>
      end

    body = "WEBP" <> image <> extra
    "RIFF" <> <<byte_size(body)::32-little>> <> body
  end

  # chunks are padded to an even size
  defp riff_chunk(type, data) do
    pad = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
    type <> <<byte_size(data)::32-little>> <> data <> pad
  end

  defp gif(kind) do
    # 1 x 1, no colour table
    header = "GIF89a" <> <<1::16-little, 1::16-little, 0, 0, 0>>

    extension =
      case kind do
        :xmp -> <<0x21, 0xFF, 11>> <> "XMP DataXMP" <> <<5>> <> "<x:xm" <> <<0>>
        :loop -> <<0x21, 0xFF, 11>> <> "NETSCAPE2.0" <> <<3, 1, 0, 0, 0>>
      end

    # one image of 1 x 1, then the trailer
    image = <<0x2C, 0::16, 0::16, 1::16-little, 1::16-little, 0, 2, 2, 0x44, 0x01, 0>>
    header <> extension <> image <> <<0x3B>>
  end

  defp write(bytes) do
    path = Path.join(System.tmp_dir!(), "embedded_#{System.unique_integer([:positive])}.bin")
    File.write!(path, bytes)
    ExUnit.Callbacks.on_exit(fn -> File.rm(path) end)
    path
  end
end
