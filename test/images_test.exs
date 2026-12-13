# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ImagesTest do
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Common.Simulation
  alias Bonfire.Files

  alias Bonfire.Files.DocumentUploader
  alias Bonfire.Files.FileDenied
  alias Bonfire.Files.IconUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.InstanceIconUploader
  alias Bonfire.Files.Media

  describe "upload" do
    # the icon is resized by an image tool
    @tag :image_tool
    test "creates transformed versions for icons" do
      assert {:ok, upload} = fake_upload(icon_file(), IconUploader)

      # resized version(s)
      assert "142x142" ==
               IconUploader.remote_url(upload)
               # String.slice(1, 10000)
               |> String.trim_leading("/")
               |> size_string()

      # assert "48x48" == IconUploader.remote_url(upload, :small) |> String.slice(1, 10000) |> size_string()

      # original file untouched # TODO?
      # assert "150x150" == IconUploader.remote_url(upload, :original) |> String.slice(1, 10000) |> size_string()
    end

    # with no resize tool at all the upload is stored untransformed, and the size is read by the `Image` library or a tool
    @tag :image_tool
    test "keeps instance icons large enough for high-density displays" do
      assert {:ok, upload} = fake_upload(image_file(), InstanceIconUploader)
      icon_path = Files.local_path(InstanceIconUploader, upload)

      assert {512, 512} == Bonfire.Files.MediaEdit.dimensions(icon_path)
    end

    # the image is resized by an image tool
    @tag :image_tool
    test "creates a transformed version for images" do
      assert {:ok, upload} = fake_upload(image_file(), ImageUploader)

      # the post image box would give 525x700, but the 600x800 upload has fewer than 2 times those pixels, so the stored default is the upload itself (`Bonfire.Files.MaxVersion.reuse_ratio?/3`)
      assert "600x800" ==
               ImageUploader.remote_url(upload)
               # String.slice(1, 10000)
               |> String.trim_leading("/")
               |> size_string()

      # original file untouched # TODO?
      # assert "600x800" == ImageUploader.remote_url(upload, :original) |> String.slice(1, 10000) |> size_string()
    end

    # the preview is made by `pdftocairo` or `vips`, so there is one only where one of them is installed
    @tag :image_tool
    test "creates thumbnail for PDF" do
      assert {:ok, upload} = fake_upload(pdf_file(), DocumentUploader)

      if Enum.any?(
           ["pdftocairo", "vips"],
           &Bonfire.Files.MediaEdit.choose_executable(:thumbnail_pdf, &1)
         ) do
        # resized version(s)
        thumb = IconUploader.remote_url(upload, :thumbnail)
        assert thumb =~ ".png"

        # assert "595x842" ==
        assert thumb
               # String.slice(1, 10000)
               |> String.trim_leading("/")
               |> size_string()

        # original file untouched # TODO?
        assert IconUploader.remote_url(upload, :default) =~ ".pdf"
      end
    end

    # `vipsthumbnail` does the stripping (the test does nothing where it isn't installed)
    @tag :image_tool
    test "strips metadata when vipsthumbnail is available" do
      vipsthumbnail = System.find_executable("vipsthumbnail")

      # Force vipsthumbnail present and others absent to test this code path
      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], vipsthumbnail || false)
      Process.put([:bonfire_files, :choose_executable, "convert"], false)
      Process.put([:bonfire_files, :choose_executable, Image], false)

      # the tools that strip a small image without re-encoding it keep the artist and copyright (by default), so this tests the re-encode: they are off
      Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
      Process.put([:bonfire_files, :choose_executable, "jpegtran"], false)

      try do
        if vipsthumbnail do
          assert Bonfire.Files.MediaEdit.choose_executable(:image, "vipsthumbnail") =~
                   "vipsthumbnail"

          refute Bonfire.Files.MediaEdit.choose_executable(:image, "convert")
          refute Bonfire.Files.MediaEdit.choose_executable(:image, Image)

          assert {:ok, upload} = fake_upload(image_with_exif_file(), ImageUploader)

          path =
            Files.local_path(ImageUploader, upload) ||
              ImageUploader.remote_url(upload) |> String.trim_leading("/")

          bin = File.read!(path)
          refute bin =~ "Exif\0\0"
        end
      after
        Process.delete([:bonfire_files, :choose_executable, Image])
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, "convert"])
      end
    end

    # the size is a maximum: a smaller image is stored at its own size, not scaled up to it (as with `convert`'s `>` and `Image`'s `resize: :down`)
    # `vipsthumbnail` does the resizing (the test does nothing where it isn't installed)
    @tag :image_tool
    test "keeps a small image at its own size when vipsthumbnail is available" do
      vipsthumbnail = System.find_executable("vipsthumbnail")

      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], vipsthumbnail || false)
      Process.put([:bonfire_files, :choose_executable, "convert"], false)
      Process.put([:bonfire_files, :choose_executable, Image], false)

      try do
        if vipsthumbnail do
          assert "150x150" == size_string(icon_file().path), "control: the fixture is 150x150"
          assert {:ok, upload} = fake_upload(icon_file(), ImageUploader)

          path =
            Files.local_path(ImageUploader, upload) ||
              ImageUploader.remote_url(upload) |> String.trim_leading("/")

          assert "150x150" == size_string(path)
        end
      after
        Process.delete([:bonfire_files, :choose_executable, Image])
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, "convert"])
      end
    end

    # ImageMagick's `convert` does the stripping
    @tag :image_tool
    test "strips metadata when convert (ImageMagick) is available" do
      # Force convert present and vipsthumbnail absent to test this code path
      Process.put([:bonfire_files, :choose_executable, "convert"], true)
      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], false)
      Process.put([:bonfire_files, :choose_executable, Image], false)
      # as above: the tools that strip without re-encoding keep the artist and copyright
      Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
      Process.put([:bonfire_files, :choose_executable, "jpegtran"], false)

      assert Bonfire.Files.MediaEdit.choose_executable(:image, "convert") =~ "convert"
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "vipsthumbnail")
      refute Bonfire.Files.MediaEdit.choose_executable(:image, Image)

      try do
        assert {:ok, upload} = fake_upload(image_with_exif_file(), ImageUploader)

        path =
          Files.local_path(ImageUploader, upload) ||
            ImageUploader.remote_url(upload) |> String.trim_leading("/")

        bin = File.read!(path)
        refute bin =~ "Exif\0\0"
      after
        Process.delete([:bonfire_files, :choose_executable, "convert"])
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, Image])
      end
    end

    # the stripping under test is the `Image` library's (the other tools are forced off), and the result is read back with it
    @tag :image_lib
    test "strips some metadata when Image library is available" do
      # Force all external tools absent to test Image library fallback, the ones that strip a kept small image without re-encoding it too (they remove the artist as well)
      Process.put([:bonfire_files, :choose_executable, Image], true)
      Process.put([:bonfire_files, :choose_executable, "convert"], false)
      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], false)
      Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
      Process.put([:bonfire_files, :choose_executable, "jpegtran"], false)

      # tell it to strip all metadata (not keeping authorship, copyright, etc) for this test 
      Process.put([:bonfire_files, :strip_author_metadata], false)

      assert Bonfire.Files.MediaEdit.choose_executable(:image, Image) == Image
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "vipsthumbnail")
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "convert")

      try do
        {:ok, image} = Image.open(image_with_exif_file().path)

        assert {:ok, exif_before} =
                 Image.exif(image)
                 |> debug("exif")

        assert e(exif_before, :make, nil) == "Sample Generator"
        assert e(exif_before, :software, nil) == "JPEG factory"
        assert e(exif_before, :artist, nil) == "JPEG artist"
        assert e(exif_before, :copyright, nil) =~ "public domain"

        assert {:ok, upload} =
                 fake_upload(image_with_exif_file(), ImageUploader)
                 |> debug("uploaded")

        path =
          Files.local_path(ImageUploader, upload) ||
            ImageUploader.remote_url(upload) |> String.trim_leading("/")

        # bin = File.read!(path)
        # refute bin =~ "Exif\0\0"

        {:ok, image} = Image.open(path)

        assert {:ok, exif_after} =
                 Image.exif(image)
                 |> debug("exif after")

        refute exif_before == exif_after
        refute e(exif_after, :make, nil) == "Sample Generator"
        refute e(exif_after, :software, nil) == "JPEG factory"

        # these are preserved
        assert e(exif_after, :artist, nil) == "JPEG artist"
        assert e(exif_after, :copyright, nil) =~ "public domain"
      after
        Process.delete([:bonfire_files, :choose_executable, Image])
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, "convert"])
        Process.delete([:bonfire_files, :strip_author_metadata])
      end
    end

    # the stripping under test is the `Image` library's (the other tools are forced off), and the result is read back with it
    @tag :image_lib
    test "can strips author metadata when Image library is available" do
      # Force all external tools absent to test Image library fallback
      Process.put([:bonfire_files, :choose_executable, Image], true)
      Process.put([:bonfire_files, :choose_executable, "convert"], false)
      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], false)

      # tell it to strip all metadata (not keeping authorship, copyright, etc) for this test 
      Process.put([:bonfire_files, :strip_author_metadata], true)

      assert Bonfire.Files.MediaEdit.choose_executable(:image, Image) == Image
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "vipsthumbnail")
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "convert")

      try do
        {:ok, image} = Image.open(image_with_exif_file().path)

        assert {:ok, exif_before} =
                 Image.exif(image)
                 |> debug("exif")

        assert e(exif_before, :make, nil) == "Sample Generator"
        assert e(exif_before, :software, nil) == "JPEG factory"
        assert e(exif_before, :artist, nil) == "JPEG artist"
        assert e(exif_before, :copyright, nil) =~ "public domain"

        assert {:ok, upload} =
                 fake_upload(image_with_exif_file(), ImageUploader)
                 |> debug("uploaded")

        path =
          Files.local_path(ImageUploader, upload) ||
            ImageUploader.remote_url(upload) |> String.trim_leading("/")

        # bin = File.read!(path)
        # refute bin =~ "Exif\0\0"

        {:ok, image} = Image.open(path)

        exif_after =
          case Image.exif(image) |> debug("exif after") do
            {:ok, exif} -> exif
            # an image stripped of everything carries no EXIF block at all, so there is nothing left to read
            {:error, _no_exif} -> %{}
          end

        refute exif_before == exif_after
        refute e(exif_after, :make, nil)
        refute e(exif_after, :software, nil)
        refute e(exif_after, :artist, nil)
        refute e(exif_after, :copyright, nil)
      after
        Process.delete([:bonfire_files, :choose_executable, Image])
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, "convert"])
        Process.delete([:bonfire_files, :strip_author_metadata])
      end
    end

    test "refuses to upload when no external tool is available to strip metadata" do
      # Force all external tools absent, the ones that strip a kept image without resizing it too (a small image with metadata is stripped by exiftool or jpegtran where there is one, and kept)
      Process.put([:bonfire_files, :choose_executable, "vipsthumbnail"], false)
      Process.put([:bonfire_files, :choose_executable, "convert"], false)
      Process.put([:bonfire_files, :choose_executable, Image], false)
      Process.put([:bonfire_files, :choose_executable, "exiftool"], false)
      Process.put([:bonfire_files, :choose_executable, "jpegtran"], false)

      refute Bonfire.Files.MediaEdit.choose_executable(:image, Image)
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "vipsthumbnail")
      refute Bonfire.Files.MediaEdit.choose_executable(:image, "convert")

      try do
        bin = File.read!(image_with_exif_file().path)
        assert bin =~ "Exif\0\0"

        assert {:error, error} = fake_upload(image_with_exif_file(), ImageUploader)
        assert inspect(error) =~ "No image processing tool available"
      after
        Process.delete([:bonfire_files, :choose_executable, "vipsthumbnail"])
        Process.delete([:bonfire_files, :choose_executable, "convert"])
        Process.delete([:bonfire_files, :choose_executable, Image])
        Process.delete([:bonfire_files, :choose_executable, "exiftool"])
        Process.delete([:bonfire_files, :choose_executable, "jpegtran"])
      end
    end
  end

  # each size is a maximum, whichever tool the server has: a smaller file keeps its size, not scaled up to it. Each tool's command runs as Waffle runs it (`tool input args output`)
  describe "a small file isn't scaled up" do
    @tools ["vipsthumbnail", "convert", "ffmpeg", "ffmpegthumbnailer"]

    setup do
      on_exit(fn ->
        for tool <- @tools, do: Process.delete([:bonfire_files, :choose_executable, tool])
      end)

      :ok
    end

    for tool <- ["vipsthumbnail", "convert"] do
      @tool tool

      test "#{tool}: an avatar smaller than its size keeps its size, and a bigger one is still cropped down" do
        if only(@tool) do
          assert "150x150" ==
                   run_tool(
                     Bonfire.Files.MediaEdit.thumbnail("a.png", 1000),
                     icon_file().path,
                     "png"
                   )

          assert "142x142" ==
                   run_tool(
                     Bonfire.Files.MediaEdit.thumbnail("a.png", 142),
                     image_file().path,
                     "png"
                   )
        end
      end

      test "#{tool}: a banner smaller than its size isn't scaled up, and a bigger one is still cropped to 3:1" do
        if only(@tool) do
          [w, h] =
            run_tool(Bonfire.Files.MediaEdit.banner("a.png", 3000, 1000), icon_file().path, "png")
            |> sizes()

          assert w <= 150 and h <= 150

          assert "300x100" ==
                   run_tool(
                     Bonfire.Files.MediaEdit.banner("a.png", 300, 100),
                     image_file().path,
                     "png"
                   )
        end
      end
    end

    # a source bigger than the box on one side only: that side is cropped, the other keeps its size
    for tool <- ["vipsthumbnail", "convert"] do
      @tool tool

      # the chosen tool does the cropping and resizing (the test does nothing where it isn't installed)
      @tag :image_tool
      test "#{tool}: a banner from a source bigger on one side only is cropped on that side only, and an avatar the same" do
        if only(@tool) do
          tall = built_png(800, 2000)
          narrow = built_png(100, 300)

          assert "800x500" ==
                   run_tool(Bonfire.Files.MediaEdit.banner("a.png", 1500, 500), tall, "png")

          assert "100x142" ==
                   run_tool(Bonfire.Files.MediaEdit.thumbnail("a.png", 142), narrow, "png")
        end
      end
    end

    for tool <- ["ffmpeg", "ffmpegthumbnailer"] do
      @tool tool

      test "#{tool}: a video's poster frame isn't scaled up past the video's size, and a bigger one is still scaled down" do
        if only(@tool) do
          # `WxH`, as `VideoUploader` gives it; the video is 640x360
          assert "640x360" ==
                   run_tool(
                     Bonfire.Files.MediaEdit.thumbnail_video("a.mp4", "1000x1000", percent: 10),
                     video_file().path,
                     "jpg"
                   )

          # ffmpegthumbnailer can't shrink: it leaves that to an image tool, so the next test covers it
          if @tool == "ffmpeg" do
            assert "320x180" ==
                     run_tool(
                       Bonfire.Files.MediaEdit.thumbnail_video("a.mp4", "320x320", percent: 10),
                       video_file().path,
                       "jpg"
                     )
          end
        end
      end
    end

    test "ffmpegthumbnailer: without the Image library, a bigger poster frame is still scaled down by the image tools" do
      if System.find_executable("ffmpegthumbnailer") &&
           (System.find_executable("vipsthumbnail") || System.find_executable("convert")) do
        Process.put([:bonfire_files, :choose_executable, "ffmpeg"], false)
        Process.put([:bonfire_files, :choose_executable, Image], false)

        assert "320x180" ==
                 run_tool(
                   Bonfire.Files.MediaEdit.thumbnail_video("a.mp4", "320x320", percent: 10),
                   video_file().path,
                   "jpg"
                 )
      end
    end

    # makes `tool` the only one `MediaEdit` finds, if it's installed (the `Image` library too is left out, as a host can lack it)
    defp only(tool) do
      for other <- @tools,
          other != tool,
          do: Process.put([:bonfire_files, :choose_executable, other], false)

      Process.put([:bonfire_files, :choose_executable, Image], false)

      path = System.find_executable(tool)
      if path, do: Process.put([:bonfire_files, :choose_executable, tool], path)
      path
    end

    # a flat PNG of the size, built here
    defp built_png(width, height) do
      path = Bonfire.Files.TestImages.solid_png!(width, height, color: {10, 120, 200})
      on_exit(fn -> File.rm(path) end)
      path
    end

    defp run_tool(transformation, input, ext) do
      output =
        Path.join(System.tmp_dir!(), "media_edit_#{System.unique_integer([:positive])}.#{ext}")

      case transformation do
        # a function transformation runs its tools itself, and gives the file it made
        {transform, _ext} when is_function(transform, 2) ->
          {:ok, %{path: made}} =
            transform.(:default, %Entrepot.LocalFile{path: input, file_name: Path.basename(input)})

          size_string(made)

        transformation ->
          {tool, args} =
            case transformation do
              {tool, args, _ext} when is_function(args) -> {tool, args.(input, output)}
              {tool, args} when is_function(args) -> {tool, args.(input, output)}
              {tool, args} -> {tool, [input | args] ++ [output]}
            end

          {_, 0} =
            System.cmd(System.find_executable(to_string(tool)), args, stderr_to_stdout: true)

          size_string(output)
      end
    end

    defp sizes(geometry), do: geometry |> String.split("x") |> Enum.map(&String.to_integer/1)
  end

  # the size of an image file as `"WxH"`, read by `MediaEdit.dimensions/1` (the `Image` library, `vipsheader` or `identify`)
  defp size_string(path) do
    {w, h} = Bonfire.Files.MediaEdit.dimensions(path)
    "#{w}x#{h}"
  end

  describe "reading the size of an image" do
    @png Path.expand("fixtures/600x800.png", __DIR__)

    defp tool_off(name), do: Process.put([:bonfire_files, :choose_executable, name], false)

    if Code.ensure_loaded?(Image) do
      test "an image's size is read when the Image library is there" do
        assert {600, 800} == Bonfire.Files.MediaEdit.dimensions(@png)
      end
    end

    if System.find_executable("vipsheader") do
      test "an image's size is read with vipsheader when the Image library is missing" do
        tool_off(Image)

        assert {600, 800} == Bonfire.Files.MediaEdit.dimensions(@png)
      end
    end

    if System.find_executable("identify") do
      test "an image's size is read with identify when neither the Image library nor vipsheader is there" do
        tool_off(Image)
        tool_off("vipsheader")

        assert {600, 800} == Bonfire.Files.MediaEdit.dimensions(@png)
      end

      test "the declared pixels of an image are read with identify when it is the only tool" do
        tool_off(Image)
        tool_off("vipsheader")

        assert 600 * 800 == Bonfire.Files.MediaEdit.declared_pixels(@png)
      end
    end

    # as in test CI, where `Image` is not compiled: the bytes of an image (eg. `Bonfire.UI.Common.SEOImage` measuring a fetched icon) are measured from their header, with no command line tool, which takes a path only
    test "the bytes of an image give its size when the Image library is missing" do
      tool_off(Image)

      assert {600, 800} == Bonfire.Files.MediaEdit.dimensions_of_bytes(File.read!(@png))
    end

    test "the bytes of an image give its size with the Image library" do
      assert {600, 800} == Bonfire.Files.MediaEdit.dimensions_of_bytes(File.read!(@png))
    end

    # `dimensions/1` takes a path: bytes given by mistake reach the command line tools, whose runner raises on them
    test "the bytes of an image given where a path is expected give no size and no crash when the Image library is missing" do
      tool_off(Image)

      assert nil == Bonfire.Files.MediaEdit.dimensions(File.read!(@png))
    end

    test "bytes that are no image give no size" do
      tool_off(Image)

      assert nil == Bonfire.Files.MediaEdit.dimensions_of_bytes("not an image")
    end

    # the header bytes of a PNG, JPEG, WebP or GIF are read with no tool (`Bonfire.Files.ImageHeader`), so the size of a file of another type is what is unknown when no tool is installed
    test "an image's size is unknown when no tool to read it is installed and it is not a PNG, JPEG, WebP or GIF" do
      tool_off(Image)
      tool_off("vipsheader")
      tool_off("identify")

      tiff = Path.expand("fixtures/gps/clean.tiff", __DIR__)

      assert nil == Bonfire.Files.MediaEdit.dimensions(tiff)
      assert nil == Bonfire.Files.MediaEdit.declared_pixels(tiff)
    end

    # every tool and the `Image` library off: the last fallback reads the size the header bytes declare
    for {name, file, size} <- [
          {"a PNG", "600x800.png", {600, 800}},
          {"a JPEG", "tn_150.jpg", {142, 142}},
          {"a progressive JPEG", "sizes/progressive_41x29.jpg", {41, 29}},
          {"a lossy WebP (VP8)", "gps/clean.webp", {400, 450}},
          {"a lossless WebP (VP8L)", "sizes/lossless_37x23.webp", {37, 23}},
          {"an animated WebP (VP8X)", "gps/gps_anim.webp", {100, 100}},
          {"a GIF", "gps/clean.gif", {400, 450}}
        ] do
      test "with every tool and Image off, the size of #{name} is read from its header bytes" do
        tool_off(Image)
        tool_off("vipsheader")
        tool_off("identify")

        path = Path.expand("fixtures/#{unquote(file)}", __DIR__)

        assert unquote(Macro.escape(size)) == Bonfire.Files.MediaEdit.dimensions(path)
        {w, h} = unquote(Macro.escape(size))
        assert w * h == Bonfire.Files.MediaEdit.declared_pixels(path)
      end
    end

    # `ImageHeader.size/1` against `vipsheader`, for every image fixture (found by `Path.wildcard`, so a new fixture is covered too)
    @fixtures_dir Path.expand("fixtures", __DIR__)
    # types the header reader doesn't read: it gives nil, where a tool may still read the size
    @unread_exts ~w(.avif .heic .tiff .svg)
    for path <-
          Path.wildcard(
            Path.join(@fixtures_dir, "**/*.{png,jpg,jpeg,gif,webp,avif,heic,tiff,svg}")
          ),
        rel = Path.relative_to(path, @fixtures_dir) do
      if Path.extname(path) in @unread_exts do
        test "ImageHeader reads no size from #{rel} (a type it doesn't read)" do
          assert nil == Bonfire.Files.ImageHeader.size(unquote(path))
        end
      else
        @tag :image_tool
        test "ImageHeader gives the size vipsheader reads for #{rel}" do
          path = unquote(path)

          # `corrupted/corrupted.jpg` has a sound header (320 x 240) and damaged scan data: both read the header, so both give 320 x 240
          assert {w, ""} = Integer.parse(vipsheader("width", path))
          assert {h, ""} = Integer.parse(vipsheader("height", path))
          assert {w, h} == Bonfire.Files.ImageHeader.size(path)
        end
      end

      test "ImageHeader reads the same size from the bytes of #{rel} as from its path" do
        path = unquote(path)

        assert Bonfire.Files.ImageHeader.size(path) ==
                 Bonfire.Files.ImageHeader.size_of_bytes(File.read!(path))
      end
    end

    for {w, h} <- [{1, 1}, {7, 3}, {640, 480}, {1000, 2}] do
      @tag :image_tool
      test "ImageHeader gives the size vipsheader reads for a solid PNG of #{w} x #{h}" do
        path = Bonfire.Files.TestImages.solid_png!(unquote(w), unquote(h))
        on_exit(fn -> File.rm(path) end)

        assert {unquote(w), unquote(h)} == Bonfire.Files.ImageHeader.size(path)

        assert {unquote(w), unquote(h)} ==
                 {vipsheader("width", path) |> String.to_integer(),
                  vipsheader("height", path) |> String.to_integer()}
      end
    end

    test "ImageHeader gives 30000 x 30000 for the huge PNG" do
      path = Path.join(System.tmp_dir!(), "huge_#{System.unique_integer([:positive])}.png")
      File.write!(path, Bonfire.Files.TestImages.huge_png())
      on_exit(fn -> File.rm(path) end)

      assert {30_000, 30_000} == Bonfire.Files.ImageHeader.size(path)
    end

    # `ImageHeader.complete?/1` on every image fixture: only the one made to be cut is not complete
    for path <-
          Path.wildcard(
            Path.join(@fixtures_dir, "**/*.{png,jpg,jpeg,gif,webp,avif,heic,tiff,svg}")
          ),
        rel = Path.relative_to(path, @fixtures_dir) do
      if rel == "corrupted/corrupted.jpg" do
        test "ImageHeader finds #{rel} cut short" do
          refute Bonfire.Files.ImageHeader.complete?(unquote(path))
        end
      else
        test "ImageHeader finds #{rel} complete (or of a type it doesn't judge)" do
          assert Bonfire.Files.ImageHeader.complete?(unquote(path))
        end
      end
    end

    test "ImageHeader.complete? is false for a missing file, and true for a file of a type it doesn't judge" do
      refute Bonfire.Files.ImageHeader.complete?("/no/such/file.png")
      path = Path.join(System.tmp_dir!(), "text_#{System.unique_integer([:positive])}.png")
      File.write!(path, "just text")
      on_exit(fn -> File.rm(path) end)
      assert Bonfire.Files.ImageHeader.complete?(path)
    end

    test "ImageHeader.complete? is false for a PNG with its last chunk cut, a JPEG with no end marker and a WebP with a RIFF size over the file" do
      png = Bonfire.Files.TestImages.solid_png(8, 8)
      jpeg = File.read!(Path.join(@fixtures_dir, "tn_150.jpg"))
      webp = File.read!(Path.join(@fixtures_dir, "sizes/lossless_37x23.webp"))

      for {ext, bytes} <- [{".png", png}, {".jpg", jpeg}, {".webp", webp}] do
        path = Path.join(System.tmp_dir!(), "cut_#{System.unique_integer([:positive])}#{ext}")
        on_exit(fn -> File.rm(path) end)

        File.write!(path, bytes)
        assert Bonfire.Files.ImageHeader.complete?(path)

        File.write!(path, binary_part(bytes, 0, byte_size(bytes) - 4))
        refute Bonfire.Files.ImageHeader.complete?(path)
      end
    end

    defp vipsheader(field, path) do
      {out, 0} = System.cmd("vipsheader", ["-f", field, path])
      String.trim(out)
    end

    test "with every tool off, the header reader gives nil for a file that is not an image, a cut header, or a missing file" do
      tool_off(Image)
      tool_off("vipsheader")
      tool_off("identify")

      text = Path.expand("fixtures/text.txt", __DIR__)
      cut = Path.join(System.tmp_dir!(), "cut_#{System.unique_integer([:positive])}.png")
      File.write!(cut, binary_part(File.read!(@png), 0, 20))
      on_exit(fn -> File.rm(cut) end)

      assert nil == Bonfire.Files.MediaEdit.dimensions(text)
      assert nil == Bonfire.Files.MediaEdit.dimensions(cut)
      assert nil == Bonfire.Files.MediaEdit.dimensions("/no/such/file.png")
    end
  end
end
