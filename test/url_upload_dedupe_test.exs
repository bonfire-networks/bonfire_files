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

  test "a different URL serving the same bytes makes a new media", %{me: me, uri: uri} do
    assert {:ok, first} = upload(me, uri)
    assert {:ok, second} = upload(me, %{uri | path: "/other.png"})

    refute second.id == first.id
    assert hits() == 2
  end

  describe "a row is reused only when its definition matches" do
    alias Bonfire.Files.{EmojiUploader, ImageUploader, Media}

    defp upload_as(me, uri, module),
      do: Files.upload(module, me, URI.to_string(uri), %{}, skip_fetching_remote: false)

    test "the same URL under two definitions makes two rows, and each is found again by its own",
         %{me: me, uri: uri} do
      assert {:ok, image} = upload_as(me, uri, ImageUploader)
      assert {:ok, emoji} = upload_as(me, uri, EmojiUploader)

      refute emoji.id == image.id
      assert hits() == 2

      assert {:ok, again_image} = upload_as(me, uri, ImageUploader)
      assert {:ok, again_emoji} = upload_as(me, uri, EmojiUploader)

      assert again_image.id == image.id
      assert again_emoji.id == emoji.id
      assert hits() == 0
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
      refute Media.reusable?(image, EmojiUploader)
      # the definition is chosen after the download: any row may be returned
      assert Media.reusable?(image, nil)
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
