# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.VersionsPerDefinitionTest do
  @moduledoc """
  One Media row holds several stored versions: per size of a definition, and (later steps) per definition.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.{Media, MediaEdit, TestSizesUploader}

  setup do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
    dir = Path.join(System.tmp_dir!(), "vpd_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, creator: creator, dir: dir}
  end

  defp stored_files(creator),
    do: Path.wildcard("data/uploads/#{creator.id}/**/*") |> Enum.filter(&File.regular?/1)

  # a PNG of the given size, built here, as an upload
  defp png_upload(dir, width, height, name \\ "pic.png") do
    path = Path.join(dir, name)

    File.cp!(Bonfire.Files.TestImages.solid_png!(width, height, color: {10, 120, 200}), path)
    %{path: path, filename: name}
  end

  defp stored_path(media, version),
    do: Files.local_path(TestSizesUploader, media, version)

  describe "a definition with 3 versions" do
    # the upload is resized by an image tool, and its stored sizes read by one
    @describetag :image_tool
    test "stores 3 files with 3 names, each of the size its transform gave", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} =
               Files.upload(TestSizesUploader, creator, png_upload(dir, 1000, 900))

      names = stored_files(creator) |> Enum.map(&Path.basename/1) |> Enum.sort()
      assert [_, _, _] = names, inspect(names)
      assert length(Enum.uniq(names)) == 3

      base = Path.rootname(Path.basename(media.path))

      assert Enum.sort(names) ==
               Enum.sort([
                 Path.basename(media.path),
                 "#{base}.test_sizes-large.png",
                 "#{base}.test_sizes-small.png"
               ])

      assert {width, _} = MediaEdit.dimensions(stored_path(media, :default))
      assert width == 800
      assert {400, 360} = MediaEdit.dimensions(stored_path(media, :large))
      assert {100, 90} = MediaEdit.dimensions(stored_path(media, :small))
    end

    test "the locator holds a map for each extra version, read from the stored file", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} =
               Files.upload(TestSizesUploader, creator, png_upload(dir, 1000, 900))

      for {version, {w, h}} <- [{"large", {400, 360}}, {"small", {100, 90}}] do
        assert %{"id" => id} =
                 map =
                 stringify(
                   media.file.metadata[version] ||
                     media.file.metadata[String.to_existing_atom(version)]
                 )

        path = stored_path(media, String.to_existing_atom(version))
        assert String.ends_with?(id, Path.basename(path))
        assert {^w, ^h} = MediaEdit.dimensions(path)
        assert map["width"] == w
        assert map["height"] == h
        assert map["size"] == File.stat!(path).size
        assert map["mediaType"] == "image/png"
      end

      assert Files.remote_url(TestSizesUploader, media, :small) !=
               Files.remote_url(TestSizesUploader, media, :large)

      # control: a definition that is not one of the image sizes has no `max`
      refute Map.has_key?(media.file.metadata, "max")
    end

    test "a row reloaded from the database answers the same", %{creator: creator, dir: dir} do
      assert {:ok, media} =
               Files.upload(TestSizesUploader, creator, png_upload(dir, 1000, 900))

      assert {:ok, reloaded} = Media.one(id: media.id)
      assert %{"id" => id, "width" => 400} = reloaded.file.metadata["large"]
      assert String.ends_with?(id, Path.basename(stored_path(reloaded, :large)))
      assert {400, 360} = MediaEdit.dimensions(stored_path(reloaded, :large))
      assert {100, 90} = MediaEdit.dimensions(stored_path(reloaded, :small))
      assert Files.remote_url(TestSizesUploader, reloaded, :small)
    end
  end

  describe "the size rule of max, on the boxes of the definitions" do
    alias Bonfire.Files.MaxVersion

    # the default boxes: post image 700 by 700, emoji 128, icon 142, instance icon 512, banner 1500 by 500
    @boxes [
      {:fit, 700, 700},
      {:fit, 128, 128},
      {:crop, 142, 142},
      {:crop, 512, 512},
      {:crop, 1500, 500}
    ]

    test "the worked sizes" do
      # the banner's scale 1 is the largest: the upload is kept whole
      assert {800, 2000} = MaxVersion.size({800, 2000}, @boxes)
      assert {1500, 1125} = MaxVersion.size({4000, 3000}, @boxes)
      assert {300, 200} = MaxVersion.size({300, 200}, @boxes)
      assert {100, 60} = MaxVersion.size({100, 60}, @boxes)
    end

    test "the boxes are inputs: a lowered banner box, and a raised post image box" do
      assert {700, 525} =
               MaxVersion.size({4000, 3000}, List.replace_at(@boxes, 4, {:crop, 600, 200}))

      assert {2000, 1500} =
               MaxVersion.size({4000, 3000}, List.replace_at(@boxes, 0, {:fit, 2000, 2000}))
    end

    test "an upload more extreme than the ratio limit is cut to it, on either axis" do
      assert {800, 4800} = MaxVersion.limit_ratio({800, 125_000}, 6)
      assert {4800, 800} = MaxVersion.limit_ratio({125_000, 800}, 6)
      assert {800, 4800} = MaxVersion.limit_ratio({800, 4800}, 6)
      assert {800, 2000} = MaxVersion.limit_ratio({800, 2000}, 6)
    end

    test "the boxes come from the definitions' own settings, never from numbers held in the rule" do
      assert {:crop, 1500, 500} in MaxVersion.boxes()
      Process.put([:bonfire_files, Bonfire.Files.ImageUploader, :max_width], 2000)
      Process.put([:bonfire_files, Bonfire.Files.ImageUploader, :max_height], 1999)
      assert {:fit, 2000, 1999} in MaxVersion.boxes()
    end
  end

  describe "max, the largest stored file of the row" do
    alias Bonfire.Files.{BannerUploader, IconUploader, ImageUploader}

    defp max_size(media), do: stored_size(media, :max)

    defp stored_size(media, version) do
      path = Files.local_path(ImageUploader, media, version)
      size = MediaEdit.dimensions(path)
      meta = media.file.metadata[to_string(version)]

      if is_map(meta) do
        assert {meta["width"], meta["height"]} == size
      end

      size
    end

    defp default_size(media),
      do: MediaEdit.dimensions(Files.local_path(ImageUploader, media, :default))

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a 4000 by 3000 upload keeps a max of 1500 by 1125, with no location", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} = Files.upload(BannerUploader, creator, png_upload(dir, 4000, 3000))
      assert {1500, 1125} = max_size(media)
      assert {1500, 500} = default_size(media)
      refute Bonfire.Files.LocationMetadata.find(Files.local_path(ImageUploader, media, :max))
    end

    test "a GPS photo keeps no location in max", %{creator: creator} do
      gps = %{path: Path.expand("fixtures/gps/gps.jpg", __DIR__), filename: "gps.jpg"}
      assert {:ok, media} = Files.upload(ImageUploader, creator, gps)
      assert Files.local_path(ImageUploader, media, :max)
      refute Bonfire.Files.LocationMetadata.find(Files.local_path(ImageUploader, media, :max))
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "the same 4000 by 3000 upload as a post image is 700 by 525", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} = Files.upload(ImageUploader, creator, png_upload(dir, 4000, 3000))
      assert {700, 525} = default_size(media)
      assert {1500, 1125} = max_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a lowered banner box changes what max keeps", %{creator: creator, dir: dir} do
      Process.put([:bonfire_files, Bonfire.Files, :max_sizes, :banner, :width], 600)
      Process.put([:bonfire_files, Bonfire.Files, :max_sizes, :banner, :height], 200)
      assert {:ok, media} = Files.upload(BannerUploader, creator, png_upload(dir, 4000, 3000))
      assert {700, 525} = max_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a raised post image box sets the size of max", %{creator: creator, dir: dir} do
      Process.put([:bonfire_files, ImageUploader, :max_width], 2000)
      Process.put([:bonfire_files, ImageUploader, :max_height], 2000)
      assert {:ok, media} = Files.upload(BannerUploader, creator, png_upload(dir, 4000, 3000))
      assert {2000, 1500} = max_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "an upload smaller than the rule's size keeps its bytes in max, which is the default file itself",
         %{creator: creator, dir: dir} do
      assert {:ok, media} = Files.upload(ImageUploader, creator, png_upload(dir, 300, 200))
      assert {300, 200} = max_size(media)
      assert media.file.metadata["max"]["id"] == media.file.id
      assert [_] = stored_files(creator)
    end

    test "an upload refused by its definition stores nothing, so no max", %{creator: creator} do
      assert {:error, _} = Files.upload(ImageUploader, creator, text_file())
      assert [] = stored_files(creator)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "no upscaling: a 100 by 60 banner and max stay 100 by 60", %{creator: creator, dir: dir} do
      assert {:ok, media} = Files.upload(BannerUploader, creator, png_upload(dir, 100, 60))
      assert {100, 60} = max_size(media)
      assert {100, 60} = default_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "an 800 by 2000 upload: max is kept whole, the banner is cut on its tall side only", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} = Files.upload(BannerUploader, creator, png_upload(dir, 800, 2000))
      assert {800, 2000} = max_size(media)
      assert {800, 500} = default_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "the same 800 by 2000 upload as an icon and as a post image", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, icon} =
               Files.upload(IconUploader, creator, png_upload(dir, 800, 2000, "a.png"))

      assert {142, 142} = default_size(icon)
      assert {800, 2000} = max_size(icon)

      assert {:ok, image} =
               Files.upload(ImageUploader, creator, png_upload(dir, 800, 2000, "b.png"), %{},
                 update_existing: :force
               )

      assert {280, 700} = default_size(image)
      assert {800, 2000} = max_size(image)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a 100 by 300 icon is 100 by 142", %{creator: creator, dir: dir} do
      assert {:ok, media} = Files.upload(IconUploader, creator, png_upload(dir, 100, 300))
      assert {100, 142} = default_size(media)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "an extreme ratio is cut to the limit before the resize, on either axis", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, tall} =
               Files.upload(BannerUploader, creator, png_upload(dir, 100, 20_000, "t.png"))

      assert {100, 600} = max_size(tall)

      assert {:ok, wide} =
               Files.upload(BannerUploader, creator, png_upload(dir, 20_000, 100, "w.png"))

      assert {600, 100} = max_size(wide)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a ratio exactly at the limit is stored as is, and 2.5 to 1 is not cropped", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, exact} =
               Files.upload(BannerUploader, creator, png_upload(dir, 800, 4800, "e.png"))

      assert {800, 4800} = max_size(exact)

      assert {:ok, plain} =
               Files.upload(BannerUploader, creator, png_upload(dir, 800, 2000, "p.png"))

      assert {800, 2000} = max_size(plain)
    end

    # the fixture (a bright band on a dark image) is drawn, and the crop read back, with the Image library; no solid-colour PNG shows where a crop was made
    @tag :image_lib
    test "the ratio crop is the attention crop, not a corner crop", %{creator: creator, dir: dir} do
      path = Path.join(dir, "bright.png")

      Image.new!(100, 20_000, color: [20, 20, 20])
      |> Image.Draw.rect!(0, 15_000, 100, 100, color: [255, 255, 255])
      |> Image.write!(path)

      assert {:ok, media} =
               Files.upload(BannerUploader, creator, %{path: path, filename: "bright.png"})

      assert {100, 600} = max_size(media)

      {:ok, img} = Image.open(Files.local_path(ImageUploader, media, :max))
      assert Image.average!(img) |> hd() > 40
    end
  end

  describe "readers resolve a definition's version, with the old fallback" do
    # the upload is resized by an image tool, and its stored sizes read by one
    @describetag :image_tool
    alias Bonfire.Files.{BannerUploader, IconUploader, ImageUploader}

    # a post image row with the icon's file added under `icon:default`, as a definition added to a row leaves it
    setup %{creator: creator, dir: dir} do
      assert {:ok, image} =
               Files.upload(ImageUploader, creator, png_upload(dir, 500, 400, "i.png"))

      assert {:ok, icon} = Files.upload(IconUploader, creator, png_upload(dir, 300, 300, "c.png"))

      added = %{
        "id" => icon.file.id,
        "width" => 142,
        "height" => 142,
        "size" => 1,
        "mediaType" => "image/png"
      }

      hand = %{
        image
        | file: %{image.file | metadata: Map.put(image.file.metadata, "icon:default", added)}
      }

      {:ok, image: image, icon: icon, hand: hand}
    end

    test "a definition the row has gets its own file, the primary keeps its own", %{
      image: image,
      icon: icon,
      hand: hand
    } do
      assert Files.local_path(IconUploader, hand) == Files.local_path(nil, icon)
      assert Files.local_path(ImageUploader, hand) == Files.local_path(nil, image)
      assert Files.remote_url(IconUploader, hand) == Files.remote_url(IconUploader, icon)
      assert Files.remote_url(ImageUploader, hand) == Files.remote_url(ImageUploader, image)
      assert Files.permanent_url(IconUploader, hand) =~ icon.file.id
      assert Files.permanent_url(ImageUploader, hand) =~ image.file.id
    end

    test "the avatar of the row is the icon file", %{icon: icon, hand: hand} do
      assert Bonfire.Common.Media.avatar_url(hand) =~ icon.file.id
    end

    test "controls: a row with no `:` key, and a definition that is not on the row, answer as before",
         %{image: image, hand: hand} do
      assert Bonfire.Common.Media.avatar_url(image) =~ image.file.id
      assert Files.local_path(IconUploader, image) == Files.local_path(nil, image)
      assert Files.local_path(BannerUploader, hand) == Files.local_path(nil, image)
      assert Files.permanent_url(BannerUploader, hand) =~ image.file.id
    end
  end

  describe "a fit definition's default reuses max when max has fewer than 2 times its pixels" do
    alias Bonfire.Files.{EmojiUploader, IconUploader, ImageUploader}

    defp dims(media, version), do: MediaEdit.dimensions(Files.local_path(nil, media, version))

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a 600 by 800 post image stores one file: the default is 600 by 800 and max is that file",
         %{creator: creator, dir: dir} do
      assert {:ok, media} = Files.upload(ImageUploader, creator, png_upload(dir, 600, 800))

      assert [_] = stored_files(creator)
      assert {600, 800} = dims(media, :default)
      assert media.file.metadata["max"]["id"] == media.file.id
      assert media.file.metadata["max"]["width"] == 600
      assert media.file.metadata["max"]["height"] == 800

      # the row records the size of what is stored (the post image box would have made it 525 by 700)
      assert {600, 800} == {media.file.metadata[:width], media.file.metadata[:height]}
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "a 4000 by 3000 post image stores two files: 700 by 525 and the 1500 by 1125 max", %{
      creator: creator,
      dir: dir
    } do
      assert {:ok, media} = Files.upload(ImageUploader, creator, png_upload(dir, 4000, 3000))

      assert [_, _] = stored_files(creator)
      assert {700, 525} = dims(media, :default)
      assert {1500, 1125} = dims(media, :max)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "an emoji of 150 by 150 (1.37 times the 128 box) stores one file, one of 190 by 190 (2.2 times) two",
         %{creator: creator, dir: dir} do
      assert {:ok, small} =
               Files.upload(EmojiUploader, creator, png_upload(dir, 150, 150, "a.png"))

      assert [_] = stored_files(creator)
      assert {150, 150} = dims(small, :default)
      assert small.file.metadata["max"]["id"] == small.file.id

      assert {:ok, bigger} =
               Files.upload(EmojiUploader, creator, png_upload(dir, 190, 190, "b.png"))

      assert {128, 128} = dims(bigger, :default)
      refute bigger.file.metadata["max"]["id"] == bigger.file.id
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "the factor is a setting: at 1 only the same size is reused", %{
      creator: creator,
      dir: dir
    } do
      Process.put([:bonfire_files, :max_reuse_pixel_factor], 1)
      assert {:ok, media} = Files.upload(ImageUploader, creator, png_upload(dir, 600, 800))

      assert [_, _] = stored_files(creator)
      assert {525, 700} = dims(media, :default)
      assert {600, 800} = dims(media, :max)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "the boundary at the 700 box: 980 by 700 (1.96 times) is one file, 990 by 700 (2 times) two",
         %{
           creator: creator,
           dir: dir
         } do
      assert {:ok, under} =
               Files.upload(ImageUploader, creator, png_upload(dir, 980, 700, "u.png"))

      assert {980, 700} = dims(under, :default)
      assert under.file.metadata["max"]["id"] == under.file.id

      assert {:ok, over} =
               Files.upload(ImageUploader, creator, png_upload(dir, 990, 700, "o.png"))

      assert {700, h} = dims(over, :default)
      assert h in [494, 495]
      assert {990, 700} = dims(over, :max)
    end

    # the upload is resized by an image tool, and its stored sizes read by one
    @tag :image_tool
    test "control: an icon keeps its own file", %{creator: creator, dir: dir} do
      assert {:ok, media} = Files.upload(IconUploader, creator, png_upload(dir, 600, 800))

      assert [_, _] = stored_files(creator)
      assert {142, 142} = dims(media, :default)
      assert {600, 800} = dims(media, :max)
    end

    test "the rule is the pixel ratio, unit" do
      assert Bonfire.Files.MaxVersion.reuse_ratio?({600, 800}, {525, 700}, 2)
      refute Bonfire.Files.MaxVersion.reuse_ratio?({1500, 1125}, {700, 525}, 2)
      assert Bonfire.Files.MaxVersion.reuse_ratio?({700, 525}, {700, 525}, 2)
      # exactly twice is not fewer than twice
      refute Bonfire.Files.MaxVersion.reuse_ratio?({990, 700}, {700, 495}, 2)
    end
  end

  describe "max of an SVG" do
    @describetag :svg_sanitizer
    @describetag skip:
                   if(Code.ensure_loaded?(SvgSanitizer),
                     do: false,
                     else: "SvgSanitizer is not compiled in this environment"
                   )

    test "is the sanitised file", %{creator: creator} do
      Bonfire.Files.TestAcceptedTypes.accept_svg([Files.ImageUploader])
      svg = %{path: Path.expand("fixtures/svg/malicious.svg", __DIR__), filename: "malicious.svg"}
      assert {:ok, media} = Files.upload(Files.ImageUploader, creator, svg)
      max = File.read!(Files.local_path(Files.ImageUploader, media, :max))
      refute max =~ "script-element"
      refute max =~ "javascript"
    end
  end

  describe "controls" do
    test "a one-version upload has no extra key in the locator's metadata beyond today's", %{
      creator: creator
    } do
      assert {:ok, media} = Files.upload(Files.IconUploader, creator, icon_file())
      extra = Map.keys(media.file.metadata) |> Enum.map(&to_string/1) |> Enum.sort()
      # `max` is the one key a row gains from this section: icons are a definition that has one
      assert extra -- ["blurhash", "height", "width", "max"] == []
    end
  end

  defp stringify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other
end
