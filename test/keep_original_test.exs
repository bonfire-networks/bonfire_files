# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.KeepOriginalTest do
  @moduledoc """
  An image upload at or under the serving size, that is close to the size it would be resized to and passes the metadata check, is stored as it is. Anything else is re-encoded as before, or refused when no tool can resize it.

  Every test uploads through `Bonfire.Files.upload/5` and reads back the files stored under the creator's directory. "Stored as it is" means a stored file with the same bytes as the upload.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.BannerUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.InstanceIconUploader
  alias Bonfire.Files.LocationMetadata
  alias Bonfire.Files.TestImages

  @fixtures Path.expand("fixtures", __DIR__)

  setup do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
    # the check `:any` (the toggle off)
    Process.put([:bonfire_files, :keep_image_metadata_except_location], false)

    # all the metadata is stripped, unless a test says otherwise (the default of the app is to keep the artist and copyright)
    Process.put([:bonfire_files, :strip_author_metadata], true)
    {:ok, creator: creator}
  end

  describe "the artist and copyright of a kept original" do
    @describetag :image_tool

    test "with `strip_author_metadata` off, exiftool keeps only those two EXIF tags (and the ICC profile)",
         %{creator: creator} do
      Process.put([:bonfire_files, :strip_author_metadata], false)
      original = File.read!(Path.join(@fixtures, "sizes/icc_exif.jpg"))
      path = write_tmp(original, ".jpg")

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.jpg"})

      assert [stored] = stored_files(creator)
      bytes = File.read!(stored)
      refute bytes == original
      assert String.contains?(bytes, "ICC_PROFILE")
      assert scan_data(bytes) == scan_data(original)
      tags = exif_tags(stored)
      assert "Artist" in tags and "Copyright" in tags
      refute "Make" in tags or "Software" in tags
      assert tags -- ["Artist", "Copyright", "ExifVersion", "YCbCrPositioning"] == []
      # what is stored passes the check
      assert nil == Bonfire.Files.EmbeddedMetadata.find(stored)
    end

    test "with `strip_author_metadata` on, it keeps no EXIF tag", %{creator: creator} do
      original = File.read!(Path.join(@fixtures, "sizes/icc_exif.jpg"))
      path = write_tmp(original, ".jpg")

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.jpg"})

      assert [stored] = stored_files(creator)
      assert exif_tags(stored) == []
      assert String.contains?(File.read!(stored), "ICC_PROFILE")
    end
  end

  defp exif_tags(path) do
    {out, _} = System.cmd("exiftool", ["-G0", "-s", "-exif:all", path])

    for [_, tag] <- Regex.scan(~r/^\[EXIF\]\s+(\S+)/m, out), do: tag
  end

  describe "an image at or under the serving size" do
    @describetag :image_tool

    test "a clean PNG within the reuse factor of its fitted size is stored with the same bytes",
         %{creator: creator} do
      {path, bytes} = solid(600, 400, {1, 2, 3})

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})
      assert kept?(creator, bytes)
    end

    test "over the serving size it is re-encoded", %{creator: creator} do
      {path, bytes} = solid(600, 400, {4, 5, 6})
      # just under the file's size, with a ratio that keeps the upload limit well above it
      Process.put([:bonfire_files, :max_image_serving_size], (byte_size(bytes) - 1) / 1_000_000)
      Process.put([:bonfire_files, :image_upload_ratio], 100)

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})
      refute kept?(creator, bytes)
    end

    test "with more than the reuse factor times the pixels of its fitted size it is re-encoded",
         %{creator: creator} do
      # 2400 x 1600 fitted into 700 x 700 is 700 x 467: eleven times fewer pixels
      {path, bytes} = solid(2400, 1600, {7, 8, 9})

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})
      refute kept?(creator, bytes)
    end

    test "a JPEG with EXIF and the check `:any` is re-encoded, and what is stored has no EXIF",
         %{creator: creator} do
      assert {:ok, _} = Files.upload(ImageUploader, creator, image_with_exif_file())

      refute kept?(creator, File.read!(image_with_exif_file().path))
      stored = stored_files(creator)
      assert stored != []
      assert Enum.all?(stored, &(not String.contains?(File.read!(&1), "Exif\0\0")))
    end

    test "a JPEG with EXIF and the check `:location` (no location in it) is stored with the same bytes",
         %{creator: creator} do
      Process.put([:bonfire_files, :keep_image_metadata_except_location], true)

      assert {:ok, _} = Files.upload(ImageUploader, creator, image_with_exif_file())
      assert kept?(creator, File.read!(image_with_exif_file().path))
    end

    test "the instance icon keeps it with the upload option `metadata_check: :location`, whatever the setting",
         %{creator: creator} do
      assert {:ok, _} =
               Files.upload(InstanceIconUploader, creator, image_with_exif_file(), %{},
                 metadata_check: :location
               )

      assert kept?(creator, File.read!(image_with_exif_file().path))
    end

    test "the instance icon re-encodes it without the option, with the setting `:any`",
         %{creator: creator} do
      assert {:ok, _} = Files.upload(InstanceIconUploader, creator, image_with_exif_file())
      refute kept?(creator, File.read!(image_with_exif_file().path))
    end

    test "the banner keeps it with the upload option `metadata_check: :location`",
         %{creator: creator} do
      assert {:ok, _} =
               Files.upload(BannerUploader, creator, image_with_exif_file(), %{},
                 metadata_check: :location
               )

      assert kept?(creator, File.read!(image_with_exif_file().path))
    end

    test "the banner re-encodes it without the option", %{creator: creator} do
      assert {:ok, _} = Files.upload(BannerUploader, creator, image_with_exif_file())
      refute kept?(creator, File.read!(image_with_exif_file().path))
    end

    test "a JPEG with a GPS location and the check `:location` is not stored as it is: refused or stripped",
         %{creator: creator} do
      Process.put([:bonfire_files, :keep_image_metadata_except_location], true)
      path = Path.join(@fixtures, "gps/gps.jpg")

      result = Files.upload(ImageUploader, creator, %{path: path, filename: "gps.jpg"})

      refute kept?(creator, File.read!(path))
      stored = stored_files(creator)
      assert Enum.all?(stored, &is_nil(LocationMetadata.find(&1)))

      case result do
        {:ok, _} -> assert stored != []
        {:error, _} -> assert stored == []
      end
    end
  end

  describe "with no resize tool" do
    setup do
      for tool <- [Image, "vipsthumbnail", "convert", "magick"],
          do: Process.put([:bonfire_files, :choose_executable, tool], false)

      :ok
    end

    test "a clean PNG under the serving size is stored as it is", %{creator: creator} do
      {path, bytes} = solid(600, 400, {11, 12, 13})

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})
      assert kept?(creator, bytes)
    end

    test "a PNG over the serving size is refused with `:no_image_tool`", %{creator: creator} do
      {path, bytes} = solid(600, 400, {14, 15, 16})
      Process.put([:bonfire_files, :max_image_serving_size], (byte_size(bytes) - 1) / 1_000_000)
      Process.put([:bonfire_files, :image_upload_ratio], 100)

      assert {:error, %Bonfire.Fail{code: :no_image_tool}} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})

      assert stored_files(creator) == []
    end

    # stripping the EXIF of a JPEG needs no tool: only a JPEG that must be turned (its EXIF orientation is not 1) needs one
    test "a JPEG with EXIF and the check `:any` is stored stripped, with no tool", %{
      creator: creator
    } do
      original = File.read!(image_with_exif_file().path)

      assert {:ok, _} = Files.upload(ImageUploader, creator, image_with_exif_file())
      assert Enum.any?(stored_bins(creator), &(scan_data(&1) == scan_data(original)))
    end

    test "a JPEG with EXIF orientation 6 and the check `:any` is refused with `:no_image_tool`",
         %{creator: creator} do
      original = File.read!(image_with_exif_file().path)

      turned =
        String.replace(
          original,
          <<1, 0x12, 0, 3, 0, 0, 0, 1, 0, 1, 0, 0>>,
          <<1, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0>>
        )

      refute turned == original
      path = write_tmp(turned, ".jpg")

      assert {:error, %Bonfire.Fail{code: :no_image_tool}} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "turned.jpg"})

      assert stored_files(creator) == []
    end

    test "a PNG that declares far too many pixels is refused by the pixel cap, though no tool can read its size",
         %{creator: creator} do
      for reader <- ["vipsheader", "identify"],
          do: Process.put([:bonfire_files, :choose_executable, reader], false)

      path = Path.join(System.tmp_dir!(), "huge_#{System.unique_integer([:positive])}.png")
      File.write!(path, TestImages.huge_png())
      on_exit(fn -> File.rm(path) end)

      assert {:error, reason} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "huge.png"})

      assert inspect(reason) =~ "too many pixels"
      assert stored_files(creator) == []
    end
  end

  describe "a kept original is stripped of its metadata, not re-encoded" do
    # the EXIF of `tn_150.jpg` as the bare TIFF block that PNG and WebP hold (a made-up one is refused by `exiftool`)
    @exif_tiff (fn ->
                  jpeg = File.read!(Path.expand("fixtures/tn_150.jpg", __DIR__))
                  {pos, _} = :binary.match(jpeg, "Exif\0\0")
                  <<_::binary-size(pos - 2), length::16, _::binary>> = jpeg
                  binary_part(jpeg, pos + 6, length - 8)
                end).()

    test "a JPEG with EXIF (check `:any`): stored with the same scan data and no metadata",
         %{creator: creator} do
      original = File.read!(image_with_exif_file().path)

      assert {:ok, _} = Files.upload(ImageUploader, creator, image_with_exif_file())

      assert stripped = Enum.find(stored_bins(creator), &(scan_data(&1) == scan_data(original)))
      refute stripped == original
      refute String.contains?(stripped, "Exif\0\0")
    end

    test "a PNG with an eXIf and a tEXt chunk: stored with the same image data and no metadata chunks",
         %{creator: creator} do
      bytes =
        TestImages.solid_png(300, 200,
          color: {21, 22, 23},
          chunks: [{"eXIf", @exif_tiff}, {"tEXt", "Comment\0hello"}]
        )

      path = write_tmp(bytes, ".png")

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "m.png"})

      assert stripped =
               Enum.find(
                 stored_bins(creator),
                 &(png_chunks(&1, ["IDAT"]) == png_chunks(bytes, ["IDAT"]))
               )

      assert png_chunks(stripped, ["eXIf", "tEXt", "iTXt", "zTXt"]) == []
      assert nil == Bonfire.Files.EmbeddedMetadata.find(write_tmp(stripped, ".png"))
    end

    test "a WebP with EXIF and XMP: stored with the same image chunk, no metadata, and it still reads",
         %{creator: creator} do
      {bytes, vp8} = webp_with_metadata()
      path = write_tmp(bytes, ".webp")

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "m.webp"})

      assert stripped = Enum.find(stored_bins(creator), &String.contains?(&1, vp8))
      stored = write_tmp(stripped, ".webp")
      assert nil == Bonfire.Files.EmbeddedMetadata.find(stored)
      assert {400, 450} == Bonfire.Files.MediaEdit.dimensions(stored)

      if System.find_executable("vipsheader") do
        assert {"400\n", 0} == System.cmd("vipsheader", ["-f", "width", stored])
      end
    end

    # a `tEXt` chunk alone is not a block the check looks for (EXIF, XMP, IPTC): it goes with the `eXIf` chunk next to it
    test "an animated PNG with an eXIf and a tEXt chunk: stored with its acTL, fcTL and fdAT chunks unchanged and no metadata chunks",
         %{creator: creator} do
      bytes =
        Path.join(@fixtures, "apng/anim_64.png")
        |> File.read!()
        |> add_png_chunk("tEXt", "Comment\0hi")
        |> add_png_chunk("eXIf", @exif_tiff)

      path = write_tmp(bytes, ".png")
      animation = ["acTL", "fcTL", "fdAT", "IDAT"]
      assert [_ | _] = png_chunks(bytes, animation)

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "a.png"})

      assert stripped =
               Enum.find(
                 stored_bins(creator),
                 &(png_chunks(&1, animation) == png_chunks(bytes, animation))
               )

      assert png_chunks(stripped, ["tEXt", "eXIf"]) == []
    end

    test "a small GIF with no metadata: stored as it is, and gifsicle is not run", %{
      creator: creator
    } do
      marker = spy_on_gifsicle()
      path = Path.join(@fixtures, "gps/clean.gif")

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "clean.gif"})

      assert kept?(creator, File.read!(path))

      # `gifsicle` is also run to look for a location (`--extension-info`): what must not run is the strip
      refute File.exists?(marker) and File.read!(marker) =~ "--no-extensions"
    end

    if System.find_executable("gifsicle") do
      test "a small GIF with an XMP extension is stripped by gifsicle and kept", %{
        creator: creator
      } do
        path = Path.join(@fixtures, "gps/gps_anim.gif")
        assert is_binary(Bonfire.Files.EmbeddedMetadata.find(path))

        assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: path, filename: "x.gif"})

        stored = stored_files(creator)
        assert stored != []
        assert Enum.all?(stored, &is_nil(Bonfire.Files.EmbeddedMetadata.find(&1)))
      end
    end

    @tag :image_tool
    test "a JPEG with EXIF orientation 6 is re-encoded, not kept (stripping its EXIF would show it turned)",
         %{creator: creator} do
      original = File.read!(image_with_exif_file().path)

      turned =
        String.replace(
          original,
          <<1, 0x12, 0, 3, 0, 0, 0, 1, 0, 1, 0, 0>>,
          <<1, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0>>
        )

      refute turned == original
      path = write_tmp(turned, ".jpg")

      assert {:ok, _} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "turned.jpg"})

      stored = stored_bins(creator)
      assert stored != []
      refute Enum.any?(stored, &(scan_data(&1) == scan_data(original)))
    end

    @tag :image_tool
    test "a PNG whose chunks can't be walked is re-encoded or refused, never stored with its metadata",
         %{creator: creator} do
      bytes = TestImages.solid_png(40, 40, color: {31, 32, 33}, chunks: [{"eXIf", @exif_tiff}])
      # a chunk that declares more bytes than the file has, before the end chunk
      broken = binary_part(bytes, 0, byte_size(bytes) - 12) <> <<9999::32, "zzzz", 1, 2, 3>>
      path = write_tmp(broken, ".png")

      Files.upload(ImageUploader, creator, %{path: path, filename: "b.png"})

      assert Enum.all?(stored_files(creator), &is_nil(Bonfire.Files.EmbeddedMetadata.find(&1)))
      refute kept?(creator, broken)
    end
  end

  # each stripping tool on its own: the others are turned off, and so is every tool that could re-encode, so a file that comes out with its pixel data unchanged was stripped by that tool
  @strip_tools ["exiftool", "jpegtran", "webpmux", "gifsicle"]

  describe "a file cut short is not kept" do
    @describetag :image_tool

    test "a PNG cut before its `IEND` chunk", %{creator: creator} do
      {_, bytes} = solid(600, 400, {10, 20, 30})
      cut = binary_part(bytes, 0, byte_size(bytes) - 12)
      path = write_tmp(cut, ".png")

      Files.upload(ImageUploader, creator, %{path: path, filename: "cut.png"})
      refute kept?(creator, cut)
    end

    test "a WebP whose RIFF size is bigger than the file", %{creator: creator} do
      bytes = File.read!(Path.join(@fixtures, "sizes/lossless_37x23.webp"))
      cut = binary_part(bytes, 0, byte_size(bytes) - 6)
      path = write_tmp(cut, ".webp")

      Files.upload(ImageUploader, creator, %{path: path, filename: "cut.webp"})
      refute kept?(creator, cut)
    end

    test "a JPEG with no end marker", %{creator: creator} do
      bytes = File.read!(Path.join(@fixtures, "sizes/progressive_41x29.jpg"))
      cut = binary_part(bytes, 0, byte_size(bytes) - 2)
      path = write_tmp(cut, ".jpg")

      Files.upload(ImageUploader, creator, %{path: path, filename: "cut.jpg"})
      refute kept?(creator, cut)
    end

    test "control: a sound PNG, JPEG and WebP are kept", %{creator: creator} do
      {png_path, png} = solid(600, 400, {11, 21, 31})
      jpeg = File.read!(Path.join(@fixtures, "sizes/progressive_41x29.jpg"))
      webp = File.read!(Path.join(@fixtures, "sizes/lossless_37x23.webp"))

      assert {:ok, _} = Files.upload(ImageUploader, creator, %{path: png_path, filename: "a.png"})

      assert {:ok, _} =
               Files.upload(ImageUploader, creator, %{
                 path: write_tmp(jpeg, ".jpg"),
                 filename: "a.jpg"
               })

      assert {:ok, _} =
               Files.upload(ImageUploader, creator, %{
                 path: write_tmp(webp, ".webp"),
                 filename: "a.webp"
               })

      assert kept?(creator, png)
      assert kept?(creator, jpeg)
      assert kept?(creator, webp)
    end
  end

  describe "each stripping tool" do
    setup do
      for tool <- [Image, "vipsthumbnail", "convert", "magick"],
          do: Process.put([:bonfire_files, :choose_executable, tool], false)

      :ok
    end

    for {tool, fixture, kind} <- [
          {"exiftool", "sizes/icc_exif.jpg", :jpeg},
          {"jpegtran", "sizes/icc_exif.jpg", :jpeg},
          {"exiftool", "sizes/icc_exif.png", :png},
          {"exiftool", "sizes/icc_exif.webp", :webp},
          {"webpmux", "sizes/icc_exif.webp", :webp},
          {"exiftool", "gps/gps_anim.gif", :gif},
          {"gifsicle", "gps/gps_anim.gif", :gif},
          {"exiftool", "apng/gps_anim_64.png", :apng}
        ] do
      if System.find_executable(tool) do
        test "#{tool} strips #{fixture}: no EXIF, XMP or IPTC left, the colour profile and the pixels stay",
             %{creator: creator} do
          tool = unquote(tool)
          kind = unquote(kind)
          path = Path.join(@fixtures, unquote(fixture))
          original = File.read!(path)

          assert is_binary(Bonfire.Files.EmbeddedMetadata.find(path)),
                 "the fixture has no metadata"

          for other <- @strip_tools -- [tool],
              do: Process.put([:bonfire_files, :choose_executable, other], false)

          # what the installed tool leaves of the location, through the same strip and check the upload uses: some versions keep it (exiftool 13.50 keeps an APNG's, 13.68 removes it), and the upload must then refuse the file rather than store where it was made
          location_left? =
            case Bonfire.Files.MediaEdit.strip_to_file(path, Path.basename(path)) do
              {:ok, copy} ->
                left = Bonfire.Files.LocationMetadata.find(copy)
                File.rm(copy)
                not is_nil(left)

              _ ->
                false
            end

          # only this tool is on for the check of the location too, which the upload makes at the end
          upload =
            Files.upload(ImageUploader, creator, %{path: path, filename: Path.basename(path)})

          if location_left? do
            assert {:error, %Bonfire.Fail{code: :location_metadata}} = upload
          else
            assert {:ok, _} = upload

            assert stripped =
                     Enum.find(stored_bins(creator), &same_pixels?(kind, &1, original)),
                   "no stored file has the pixels of the upload"

            refute stripped == original

            assert nil ==
                     Bonfire.Files.EmbeddedMetadata.find(write_tmp(stripped, Path.extname(path)))

            if icc?(kind, original),
              do: assert(icc?(kind, stripped), "the colour profile is gone")
          end
        end
      end
    end

    @tag :image_tool
    test "with every stripper off, an image with metadata is re-encoded, and what is stored has none",
         %{creator: creator} do
      for tool <- @strip_tools, do: Process.put([:bonfire_files, :choose_executable, tool], false)

      for tool <- [Image, "vipsthumbnail", "convert", "magick"],
          do: Process.delete([:bonfire_files, :choose_executable, tool])

      path = Path.join(@fixtures, "sizes/icc_exif.jpg")
      original = File.read!(path)

      assert {:ok, _} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "icc_exif.jpg"})

      stored = stored_files(creator)
      assert stored != []
      refute Enum.any?(stored_bins(creator), &(scan_data(&1) == scan_data(original)))
      assert Enum.all?(stored, &is_nil(Bonfire.Files.EmbeddedMetadata.find(&1)))
    end

    @tag :image_tool
    test "a PNG with metadata and no exiftool is re-encoded (no other tool strips a PNG)", %{
      creator: creator
    } do
      for tool <- @strip_tools, do: Process.put([:bonfire_files, :choose_executable, tool], false)

      for tool <- [Image, "vipsthumbnail", "convert", "magick"],
          do: Process.delete([:bonfire_files, :choose_executable, tool])

      path = Path.join(@fixtures, "sizes/icc_exif.png")
      original = File.read!(path)

      assert {:ok, _} =
               Files.upload(ImageUploader, creator, %{path: path, filename: "icc_exif.png"})

      refute Enum.any?(
               stored_bins(creator),
               &(png_chunks(&1, ["IDAT"]) == png_chunks(original, ["IDAT"]))
             )

      assert Enum.all?(stored_files(creator), &is_nil(Bonfire.Files.EmbeddedMetadata.find(&1)))
    end
  end

  # whether `bytes` has the pixel data (or frames) of `original`
  defp same_pixels?(:jpeg, bytes, original), do: scan_data(bytes) == scan_data(original)

  defp same_pixels?(:png, bytes, original),
    do: png_chunks(bytes, ["IDAT"]) == png_chunks(original, ["IDAT"])

  defp same_pixels?(:apng, bytes, original),
    do:
      png_chunks(bytes, ["IDAT", "acTL", "fcTL", "fdAT"]) ==
        png_chunks(original, ["IDAT", "acTL", "fcTL", "fdAT"])

  defp same_pixels?(:webp, bytes, original) do
    vp8 = webp_image_chunk(original)
    is_binary(vp8) and String.contains?(bytes, vp8)
  end

  # frames: the same number, of the same size
  defp same_pixels?(:gif, bytes, original),
    do: gif_info(bytes) == gif_info(original) and gif_info(bytes) != nil

  defp icc?(:jpeg, bytes), do: String.contains?(bytes, "ICC_PROFILE")
  defp icc?(:webp, bytes), do: String.contains?(bytes, "ICCP")
  defp icc?(k, bytes) when k in [:png, :apng], do: png_chunks(bytes, ["iCCP"]) != []
  defp icc?(:gif, _), do: false

  # the `VP8 ` or `VP8L` chunk of a WebP, with its header
  defp webp_image_chunk(<<"RIFF", _::32, "WEBP", chunks::binary>>), do: find_webp_chunk(chunks)
  defp webp_image_chunk(_), do: nil

  defp find_webp_chunk(<<type::binary-size(4), size::32-little, rest::binary>>) do
    padded = size + rem(size, 2)

    case rest do
      <<data::binary-size(size), _::binary-size(padded - size), after_chunk::binary>> ->
        if type in ["VP8 ", "VP8L"],
          do: type <> <<size::32-little>> <> data,
          else: find_webp_chunk(after_chunk)

      _ ->
        nil
    end
  end

  defp find_webp_chunk(_), do: nil

  # `gifsicle --info` of the bytes (the frames and their sizes), or nil with no gifsicle
  defp gif_info(bytes) do
    if exe = System.find_executable("gifsicle") do
      path = write_tmp(bytes, ".gif")
      {out, _} = System.cmd(exe, ["--info", path])

      out
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ ~r/^\s*\+ image|^\* /))
      |> Enum.map(&String.replace(&1, path, ""))
    end
  end

  defp stored_bins(creator), do: Enum.map(stored_files(creator), &File.read!/1)

  defp write_tmp(bytes, ext) do
    path = Path.join(System.tmp_dir!(), "keep_#{System.unique_integer([:positive])}#{ext}")
    File.write!(path, bytes)
    on_exit(fn -> File.rm(path) end)
    path
  end

  # what follows the start of the scan: the image data of a JPEG
  defp scan_data(jpeg), do: jpeg |> :binary.split(<<0xFF, 0xDA>>) |> List.last()

  # `[{type, data}]` of the PNG chunks of the given types, in order
  defp png_chunks(<<_signature::binary-size(8), rest::binary>>, types),
    do: do_png_chunks(rest, types)

  defp png_chunks(_, _), do: []

  defp do_png_chunks(
         <<length::32, type::binary-size(4), data::binary-size(length), _crc::32, rest::binary>>,
         types
       ) do
    here = if type in types, do: [{type, data}], else: []
    here ++ do_png_chunks(rest, types)
  end

  defp do_png_chunks(_, _), do: []

  # a chunk after the header
  defp add_png_chunk(<<head::binary-size(33), rest::binary>>, type, data),
    do:
      head <>
        <<byte_size(data)::32>> <> type <> data <> <<:erlang.crc32([type, data])::32>> <> rest

  # `gps/clean.webp` (a lossy image of 400 x 450) in an extended file with an EXIF and an XMP chunk, and its image chunk
  defp webp_with_metadata do
    <<"RIFF", _::32-little, "WEBP", vp8::binary>> =
      File.read!(Path.join(@fixtures, "gps/clean.webp"))

    exif = riff("EXIF", @exif_tiff)
    xmp = riff("XMP ", "<x:xmpmeta/>")
    # flags: EXIF (8) and XMP (4); the canvas is the size of the image, minus 1
    vp8x = riff("VP8X", <<0x0C, 0, 0, 0, 399::24-little, 449::24-little>>)
    body = "WEBP" <> vp8x <> vp8 <> exif <> xmp
    {"RIFF" <> <<byte_size(body)::32-little>> <> body, vp8}
  end

  defp riff(type, data) do
    pad = if rem(byte_size(data), 2) == 1, do: <<0>>, else: <<>>
    type <> <<byte_size(data)::32-little>> <> data <> pad
  end

  # `gifsicle` as a script that leaves a marker file when it is run
  defp spy_on_gifsicle do
    id = System.unique_integer([:positive])
    marker = Path.join(System.tmp_dir!(), "gifsicle_ran_#{id}")
    script = Path.join(System.tmp_dir!(), "gifsicle_spy_#{id}.sh")
    File.write!(script, "#!/bin/sh\necho \"$@\" >> #{marker}\nexit 0\n")
    File.chmod!(script, 0o755)
    on_exit(fn -> File.rm(script) && File.rm(marker) end)
    Process.put([:bonfire_files, :choose_executable, "gifsicle"], script)
    marker
  end

  # a solid PNG on disk, and its bytes; each test gives its own colour so no two uploads share a hash
  defp solid(width, height, color) do
    path = TestImages.solid_png!(width, height, color: color)
    on_exit(fn -> File.rm(path) end)
    {path, File.read!(path)}
  end

  defp stored_files(creator) do
    Path.wildcard("data/uploads/#{creator.id}/**/*") |> Enum.filter(&File.regular?/1)
  end

  # whether a file stored for the creator is the upload's own bytes
  defp kept?(creator, bytes), do: Enum.any?(stored_files(creator), &(File.read!(&1) == bytes))
end
