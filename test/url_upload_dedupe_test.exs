# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.UrlUploadDedupeTest do
  @moduledoc """
  Uploading a URL that was already downloaded returns the Media it made, found again by its URL, instead of downloading and storing it again. The site is a real local server (see `Bonfire.Files.RemoteTestServers`) that reports every request it gets.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.RemoteTestServers

  alias Bonfire.Files

  @png File.read!(Bonfire.Files.Simulation.icon_file().path)

  setup do
    use_real_http_adapter()
    {:ok, me: fake_user!(), uri: static_server(:s, "image/png", @png)}
  end

  defp upload(me, uri, opts \\ []),
    do: Files.upload(nil, me, URI.to_string(uri), %{}, [skip_fetching_remote: false] ++ opts)

  defp hits(acc \\ 0) do
    receive do
      {:s, :hit} -> hits(acc + 1)
    after
      100 -> acc
    end
  end

  test "the same URL uploaded twice returns the same media and is downloaded once", %{
    me: me,
    uri: uri
  } do
    assert {:ok, first} = upload(me, uri)
    assert {:ok, second} = upload(me, uri)

    assert second.id == first.id
    assert hits() == 1
  end

  test "the stored media has the URL in metadata urls", %{me: me, uri: uri} do
    assert {:ok, media} = upload(me, uri)

    assert URI.to_string(uri) in List.wrap(
             e(media.metadata, "urls", nil) || e(media.metadata, :urls, nil)
           )

    assert {:ok, reloaded} = Files.Media.get_by_url(URI.to_string(uri))
    assert reloaded.id == media.id
  end

  test "the stored media records the hash of the bytes the server sent", %{me: me, uri: uri} do
    assert {:ok, media} = upload(me, uri)
    assert {:ok, reloaded} = Files.Media.one(id: media.id)

    assert reloaded.metadata["original_hash"] ==
             "sha256:" <> Base.encode16(:crypto.hash(:sha256, @png), case: :lower)
  end

  test "update_existing: :force downloads the URL again", %{me: me, uri: uri} do
    assert {:ok, _} = upload(me, uri)
    assert {:ok, _} = upload(me, uri, update_existing: :force)

    assert hits() == 2
  end

  # the same creator uploading the same bytes gets their row back, whatever the URL (see `Bonfire.Files.OriginalHash`)
  test "a different URL serving the same bytes is downloaded again, and gives the same creator the same media",
       %{me: me, uri: uri} do
    assert {:ok, first} = upload(me, uri)
    assert {:ok, second} = upload(me, %{uri | path: "/other.png"})

    assert second.id == first.id
    assert hits() == 2
  end

  test "the second URL of the same bytes is recorded on the creator's media, so it is not downloaded again",
       %{me: me, uri: uri} do
    other = %{uri | path: "/other.png"}
    assert {:ok, first} = upload(me, uri)
    assert {:ok, _} = upload(me, other)

    assert {:ok, reloaded} = Files.Media.one(id: first.id)
    assert URI.to_string(other) in List.wrap(e(reloaded.metadata, "urls", nil))

    assert {:ok, third} = upload(me, other)
    assert third.id == first.id
    assert hits() == 2
  end

  test "a different URL serving the same bytes makes a new media for another creator, holding the same file",
       %{me: me, uri: uri} do
    assert {:ok, first} = upload(me, uri)
    assert {:ok, second} = upload(fake_user!(), %{uri | path: "/other.png"})

    refute second.id == first.id
    assert second.file.id == first.file.id
    assert hits() == 2
  end

  describe "a row is reused only when its definition matches" do
    alias Bonfire.Files.{EmojiUploader, ImageUploader, Media}

    defp upload_as(me, uri, module),
      do: Files.upload(module, me, URI.to_string(uri), %{}, skip_fetching_remote: false)

    test "the same URL under two definitions is one row with a version of each, and one request",
         %{me: me, uri: uri} do
      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, emoji} = upload_as(me, uri, EmojiUploader)

      assert emoji.id == image.id
      assert hits() == 1

      assert {:ok, again_image} = upload_as(me, uri, ImageUploader)
      assert {:ok, again_emoji} = upload_as(me, uri, EmojiUploader)

      assert again_image.id == image.id
      assert again_emoji.id == image.id
      assert hits() == 0
      assert {:ok, reloaded} = Media.one(id: image.id)
      assert is_map(reloaded.file.metadata["emoji:default"])
    end

    test "the same URL under the same definition is one row and one hit", %{me: me, uri: uri} do
      assert {:ok, first} = upload_as(me, uri, ImageUploader)
      assert {:ok, second} = upload_as(me, uri, ImageUploader)

      assert second.id == first.id
      assert hits() == 1
    end

    test "a hotlink row is reused under any definition", %{me: me} do
      url = "https://example.com/hotlink-reuse.png"

      assert {:ok, hotlink} =
               Files.upload(ImageUploader, me, url, %{}, skip_fetching_remote: true)

      assert {:ok, same} = Files.upload(EmojiUploader, me, url, %{}, skip_fetching_remote: true)
      assert same.id == hotlink.id
    end

    test "reusable?/2", %{me: me, uri: uri} do
      assert {:ok, hotlink} =
               Files.upload(ImageUploader, me, "https://example.com/r.png", %{},
                 skip_fetching_remote: true
               )

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, image} = Media.one(id: image.id)

      assert Media.reusable?(hotlink, EmojiUploader)
      assert Media.reusable?(image, ImageUploader)
      # a row with a `max` can have the versions of another definition added
      assert Media.reusable?(image, EmojiUploader)

      # control: a row from before (no `max`) can not
      old = %{image | file: %{image.file | metadata: Map.delete(image.file.metadata, "max")}}
      refute Media.reusable?(old, EmojiUploader)
      assert Media.reusable?(old, ImageUploader)
      # the definition is chosen after the download: any row may be returned
      assert Media.reusable?(image, nil)
    end
  end

  describe "a definition added to the row of a URL already stored" do
    # the versions added are made by an image tool, and their sizes read by one
    @describetag :image_tool
    alias Bonfire.Files.{BannerUploader, IconUploader, ImageUploader, Media, MediaEdit}

    defp png_bytes(width, height, color \\ [10, 120, 200]),
      do: Bonfire.Files.TestImages.solid_png(width, height, color: List.to_tuple(color))

    # serves `bytes` at its own URL, as `tag`
    defp serve(tag, bytes, type \\ "image/png"),
      do: static_server(tag, type, bytes)

    defp reload(media) do
      assert {:ok, media} = Media.one(id: media.id)
      media
    end

    # the size of a stored version, read from its file and checked against what the locator says
    defp size_of(media, version) do
      media = reload(media)
      size = MediaEdit.dimensions(Files.local_path(nil, media, version))
      meta = media.file.metadata[to_string(version)]
      if is_map(meta), do: assert({meta["width"], meta["height"]} == size)
      size
    end

    defp hit_count(tag, acc \\ 0) do
      receive do
        {^tag, :hit} -> hit_count(tag, acc + 1)
      after
        100 -> acc
      end
    end

    test "an image URL used as an icon is one row, one request, and the icon is a square", %{
      me: me
    } do
      uri = serve(:a, png_bytes(600, 400))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, icon} = upload_as(me, uri, IconUploader)

      assert icon.id == image.id
      assert hit_count(:a) == 1
      icon = reload(icon)
      assert icon.metadata["module"] == to_string(ImageUploader)
      assert is_map(icon.file.metadata["icon:default"])
      side = IconUploader.max_size()
      assert {^side, ^side} = size_of(icon, "icon:default")
    end

    test "the other order: the image made from max is at the image box size, not the icon's", %{
      me: me
    } do
      uri = serve(:b, png_bytes(2000, 1500))

      assert {:ok, icon} = upload_as(me, uri, IconUploader)
      assert {:ok, again} = upload_as(me, uri, ImageUploader)

      assert again.id == icon.id
      assert hit_count(:b) == 1
      assert {1500, 1125} = size_of(icon, :max)
      assert {700, 525} = size_of(icon, "image:default")
    end

    test "a third definition keeps the keys of the first two", %{me: me} do
      uri = serve(:c, png_bytes(2000, 1500))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, IconUploader)
      assert {:ok, _} = upload_as(me, uri, BannerUploader)

      meta = reload(image).file.metadata
      assert is_map(meta["icon:default"]) and is_map(meta["banner:default"])
      assert {1500, 500} = size_of(image, "banner:default")
    end

    test "a GPS photo under two definitions leaves no stored version with a location", %{me: me} do
      gps = File.read!(Path.expand("fixtures/gps/gps.jpg", __DIR__))
      uri = serve(:d, gps, "image/jpeg")

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, IconUploader)

      meta = reload(image).file.metadata

      for key <- ["max", "icon:default"] do
        assert is_map(meta[key])
        refute Bonfire.Files.LocationMetadata.find(Files.local_path(nil, reload(image), key))
      end

      refute Bonfire.Files.LocationMetadata.find(Files.local_path(nil, reload(image)))
    end

    test "a row from before (no max) gives a new row for the second definition, as now", %{me: me} do
      uri = serve(:e, png_bytes(600, 400))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)

      Bonfire.Common.Config.repo().update_all(
        Ecto.Query.from(m in Media,
          where: m.id == ^image.id,
          update: [
            set: [
              file:
                fragment("jsonb_set(?, '{metadata}', (? -> 'metadata') - 'max')", m.file, m.file)
            ]
          ]
        ),
        []
      )

      assert {:ok, icon} = upload_as(me, uri, IconUploader)
      refute icon.id == image.id
      assert hit_count(:e) == 2
    end

    test "two rows that share the file both get the added definition, and an unrelated row does not",
         %{me: me} do
      uri = serve(:f, png_bytes(600, 400))
      other = serve(:g, png_bytes(300, 300))

      assert {:ok, a} = upload_as(me, uri, ImageUploader)
      assert {:ok, unrelated} = upload_as(me, other, ImageUploader)

      # a second row holding a copy of the locator of the first, as another creator's upload of the same bytes leaves
      {:ok, b} =
        Media.insert(
          fake_user!(),
          "copy-of-" <> a.id,
          %{size: a.size, media_type: a.media_type, module: ImageUploader},
          %{file: reload(a).file}
        )

      assert {:ok, _} = upload_as(me, uri, IconUploader)

      assert is_map(reload(a).file.metadata["icon:default"])
      assert reload(b).file.metadata["icon:default"] == reload(a).file.metadata["icon:default"]
      refute Map.has_key?(reload(unrelated).file.metadata, "icon:default")
    end

    test "no upscaling: a 300 by 200 image then a banner and an icon", %{me: me} do
      uri = serve(:h, png_bytes(300, 200))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, BannerUploader)
      assert {300, 200} = size_of(image, "banner:default")
      assert {:ok, _} = upload_as(me, uri, IconUploader)
      assert {142, 142} = size_of(image, "icon:default")
    end

    test "no upscaling: a 100 by 60 image then an icon", %{me: me} do
      uri = serve(:i, png_bytes(100, 60))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, IconUploader)
      assert {100, 60} = size_of(image, "icon:default")
    end

    test "an 800 by 2000 image as an icon then a banner, and as a banner then a post image", %{
      me: me
    } do
      a = serve(:j, png_bytes(800, 2000))

      assert {:ok, icon} = upload_as(me, a, IconUploader)
      assert {:ok, _} = upload_as(me, a, BannerUploader)
      assert {800, 2000} = size_of(icon, :max)
      assert {800, 500} = size_of(icon, "banner:default")

      b = serve(:k, png_bytes(800, 2000, [200, 50, 50]))
      assert {:ok, banner} = upload_as(me, b, BannerUploader)
      assert {:ok, _} = upload_as(me, b, ImageUploader)
      assert {280, 700} = size_of(banner, "image:default")
    end

    test "a 4000 by 3000 banner then a post image: max is 1500 by 1125, the image 700 by 525", %{
      me: me
    } do
      uri = serve(:l, png_bytes(4000, 3000))

      assert {:ok, banner} = upload_as(me, uri, BannerUploader)
      assert {:ok, _} = upload_as(me, uri, ImageUploader)
      assert {1500, 1125} = size_of(banner, :max)
      assert {700, 525} = size_of(banner, "image:default")
    end

    test "the box is read when the definition is added, not when the row was made", %{me: me} do
      uri = serve(:m, png_bytes(4000, 3000))

      assert {:ok, banner} = upload_as(me, uri, BannerUploader)
      Process.put([:bonfire_files, ImageUploader, :max_width], 500)
      Process.put([:bonfire_files, ImageUploader, :max_height], 500)
      assert {:ok, _} = upload_as(me, uri, ImageUploader)
      assert {500, 375} = size_of(banner, "image:default")
    end

    test "an added version is never bigger than max, and a bigger source is still cut to the box",
         %{
           me: me
         } do
      uri = serve(:n, png_bytes(2400, 1600))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, BannerUploader)
      {max_w, max_h} = size_of(image, :max)
      {w, h} = size_of(image, "banner:default")
      assert w <= max_w and h <= max_h
      assert {1500, 500} = {w, h}
    end

    test "an extreme ratio: an 100 by 20000 image then a banner", %{me: me} do
      uri = serve(:o, png_bytes(100, 20_000))

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, _} = upload_as(me, uri, BannerUploader)
      assert {100, 600} = size_of(image, :max)
      assert {100, 500} = size_of(image, "banner:default")
    end
  end

  describe "a definition that refuses the stored file" do
    alias Bonfire.Files.{IconUploader, ImageUploader, Media}
    @describetag :svg_sanitizer
    @describetag skip:
                   if(Code.ensure_loaded?(SvgSanitizer),
                     do: false,
                     else: "SvgSanitizer is not compiled in this environment"
                   )

    test "an SVG as an icon after a post image is refused, and the row is as it was", %{me: me} do
      Bonfire.Files.TestAcceptedTypes.accept_svg([ImageUploader])
      svg = File.read!(Path.expand("fixtures/svg/normal.svg", __DIR__))
      uri = static_server(:p, "image/svg+xml", svg)

      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      {:ok, before} = Media.one(id: image.id)

      assert {:error, _} = upload_as(me, uri, IconUploader)
      assert {:ok, after_refusal} = Media.one(id: image.id)
      assert after_refusal.file == before.file
    end
  end

  test "control: with skip_fetching_remote the same URL still returns the same media", %{me: me} do
    url = "https://example.com/dedupe-control.png"

    assert {:ok, first} = Files.upload(nil, me, url, %{}, skip_fetching_remote: true)
    assert {:ok, second} = Files.upload(nil, me, url, %{}, skip_fetching_remote: true)

    assert second.id == first.id
    assert first.path == url
  end
end
