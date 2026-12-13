# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ApPublishDimensionsTest do
  @moduledoc """
  An Image or Video attachment we federate carries `width` and `height` (in pixels) of the stored file, so a receiver can reserve its room. A row records them only when they differ from its definition's preset size, and one with none falls back to the preset.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.BannerUploader
  alias Bonfire.Files.IconUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.Media
  alias Bonfire.Files.MediaEdit

  @cutoffs Bonfire.Common.Settings.IdCutoffs

  # the image tools (vips or ImageMagick) are not on the CI runner, as `images_test.exs` notes
  yes? = ~w(true yes 1)
  @tools System.get_env("CI") not in yes?

  # the media as the DB holds it (string keys in its metadata)
  defp uploaded(definition, width, height) do
    path = Path.join(System.tmp_dir!(), "wh_#{System.unique_integer([:positive])}.png")
    on_exit(fn -> File.rm(path) end)
    Image.new!(width, height, color: [200, 80, 40]) |> Image.write!(path)

    assert {:ok, media} = fake_upload(%{path: path, filename: "wh.png"}, definition)
    assert {:ok, media} = Media.one(id: media.id)
    media
  end

  defp stored_size(media) do
    media |> then(&Files.local_path(nil, &1)) |> MediaEdit.dimensions()
  end

  defp file_metadata(media), do: Map.new(media.file.metadata, fn {k, v} -> {to_string(k), v} end)

  defp sent(media) do
    out = Files.ap_publish_activity(media)
    {out["width"], out["height"]}
  end

  defp with_cutoff(recorded) do
    original = Application.get_env(:bonfire_common, @cutoffs)
    Application.put_env(:bonfire_common, @cutoffs, recorded: recorded)

    on_exit(fn ->
      case original do
        nil -> Application.delete_env(:bonfire_common, @cutoffs)
        v -> Application.put_env(:bonfire_common, @cutoffs, v)
      end
    end)
  end

  if @tools do
    describe "recorded on upload" do
      test "a post image that was resized stores and sends the size it was stored at" do
        media = uploaded(ImageUploader, 1200, 1600)
        {width, height} = stored_size(media)

        # control: the upload was resized, so the stored size is not the one uploaded
        assert {width, height} != {1200, 1600}

        assert %{"width" => ^width, "height" => ^height} = Media.metadata(media)
        assert {^width, ^height} = sent(media)
      end

      test "an icon resized to the preset stores none, and sends the preset" do
        media = uploaded(IconUploader, 400, 300)

        assert {142, 142} = stored_size(media)
        refute Map.has_key?(file_metadata(media), "width")
        refute Map.has_key?(file_metadata(media), "height")
        assert {142, 142} = sent(media)
      end

      test "an icon smaller than the preset stores and sends its own size" do
        media = uploaded(IconUploader, 100, 100)

        assert {100, 100} = stored_size(media)
        assert %{"width" => 100, "height" => 100} = file_metadata(media)
        assert {100, 100} = sent(media)
      end

      test "a banner resized to the preset stores none, and sends the preset" do
        media = uploaded(BannerUploader, 2400, 1600)

        assert {1500, 500} = stored_size(media)
        refute Map.has_key?(file_metadata(media), "width")
        assert {1500, 500} = sent(media)
      end

      test "a banner smaller than the preset stores and sends its own size" do
        media = uploaded(BannerUploader, 900, 300)

        assert {900, 300} = stored_size(media)
        assert %{"width" => 900, "height" => 300} = file_metadata(media)
        assert {900, 300} = sent(media)
      end
    end

    describe "the API metadata" do
      test "returns what is sent, the preset included" do
        for {definition, width, height} <- [
              {ImageUploader, 1200, 1600},
              {IconUploader, 400, 300},
              {IconUploader, 100, 100},
              {BannerUploader, 2400, 1600}
            ] do
          media = uploaded(definition, width, height)

          assert {w, h} = sent(media)
          assert %{"width" => ^w, "height" => ^h} = Media.metadata(media)
        end
      end
    end

    describe "media from before the cutoff recorded for the stored size" do
      test "send none, even the stored ones" do
        media = uploaded(ImageUploader, 1200, 1600)
        icon = uploaded(IconUploader, 400, 300)
        assert {_, _} = sent(media)

        with_cutoff(media_stored_size_since: String.duplicate("Z", 26))

        assert {nil, nil} = sent(media)
        assert {nil, nil} = sent(icon)
      end

      test "an instance with no cutoff recorded yet sends none" do
        media = uploaded(ImageUploader, 1200, 1600)

        with_cutoff([])

        assert {nil, nil} = sent(media)
      end
    end
  end

  describe "audio and documents" do
    test "send none, even a row that holds them" do
      for {media_type, type} <- [{"audio/mpeg", "Audio"}, {"application/pdf", "Document"}] do
        id = Needle.UID.generate(Media)

        media = %Media{
          id: id,
          creator_id: Needle.UID.generate(),
          path: "uploads/#{id}",
          media_type: media_type,
          size: 1234,
          metadata: %{"width" => 10, "height" => 20}
        }

        assert %{"type" => ^type} = out = Files.ap_publish_activity(media)
        refute Map.has_key?(out, "width")
        refute Map.has_key?(out, "height")
      end
    end

    test "uploaded ones send none" do
      assert {:ok, media} = fake_upload(pdf_file(), Bonfire.Files.DocumentUploader)
      assert %{"type" => "Document"} = out = Files.ap_publish_activity(media)
      refute Map.has_key?(out, "width")
      refute Map.has_key?(Media.metadata(media), "width")
    end
  end

  describe "a video" do
    defp video(metadata) do
      id = Needle.UID.generate(Media)

      %Media{
        id: id,
        creator_id: Needle.UID.generate(),
        path: "uploads/#{id}",
        media_type: "video/mp4",
        size: 1234,
        metadata: metadata
      }
    end

    test "sends the width and height it holds" do
      assert %{"type" => "Video", "width" => 640, "height" => 360} =
               Files.ap_publish_activity(video(%{"width" => 640, "height" => 360}))
    end

    test "holding none sends none" do
      assert %{"type" => "Video"} = out = Files.ap_publish_activity(video(%{}))
      refute Map.has_key?(out, "width")
      refute Map.has_key?(out, "height")
    end
  end

  describe "the list of stored versions of a row" do
    # its fixture images are built with the Image library
    @describetag :image_lib
    alias Bonfire.Files.TestSizesUploader

    test "gives each stored size, the largest first, with the url and size of its file" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)

      path = Path.join(System.tmp_dir!(), "sizes_#{System.unique_integer([:positive])}.png")
      Image.new!(1000, 900, color: [10, 120, 200]) |> Image.write!(path)
      on_exit(fn -> File.rm(path) end)

      assert {:ok, media} =
               Files.upload(TestSizesUploader, creator, %{path: path, filename: "s.png"})

      assert {:ok, media} = Media.one(id: media.id)

      assert [first, second, third] = Files.stored_versions_list(media)

      assert [{800, 720}, {400, 360}, {100, 90}] =
               Enum.map([first, second, third], &{&1.width, &1.height})

      assert length(Enum.uniq_by([first, second, third], & &1.url)) == 3

      for {entry, version} <- [{first, nil}, {second, "large"}, {third, "small"}] do
        file = Files.local_path(nil, media, version)
        assert {entry.width, entry.height} == MediaEdit.dimensions(file)
        assert entry.size == File.stat!(file).size
        assert entry.media_type == "image/png"
        assert entry.url =~ "/files/redir/"
      end
    end

    test "lists the version a fit definition added (a post image), not a crop one (an icon), each url once" do
      alias Bonfire.Files.RemoteTestServers
      RemoteTestServers.use_real_http_adapter()
      me = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)

      bytes =
        Image.new!(1600, 1000, color: [10, 120, 200]) |> Image.write!(:memory, suffix: ".png")

      uri = RemoteTestServers.static_server(:q112, "image/png", bytes) |> URI.to_string()
      upload_as = &Files.upload(&1, me, uri, %{}, skip_fetching_remote: false)

      assert {:ok, banner} = upload_as.(BannerUploader)
      assert {:ok, _} = upload_as.(ImageUploader)
      assert {:ok, _} = upload_as.(IconUploader)
      assert {:ok, media} = Media.one(id: banner.id)

      # control: both added versions are in the row
      assert is_map(media.file.metadata["image:default"])
      assert is_map(media.file.metadata["icon:default"])

      list = Files.stored_versions_list(media)
      sizes = Enum.map(list, &{&1.width, &1.height})

      assert {700, 438} in sizes
      refute {IconUploader.max_size(), IconUploader.max_size()} in sizes
      assert length(Enum.uniq_by(list, & &1.url)) == length(list)
      assert sizes == Enum.sort_by(sizes, fn {w, h} -> -((w || 0) * (h || 0)) end)
    end

    test "a banner reused as a post image lists both its own file and the post image's file" do
      alias Bonfire.Files.RemoteTestServers
      RemoteTestServers.use_real_http_adapter()
      me = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)

      bytes =
        Image.new!(1600, 1000, color: [10, 120, 200]) |> Image.write!(:memory, suffix: ".png")

      uri = RemoteTestServers.static_server(:q383, "image/png", bytes) |> URI.to_string()
      upload_as = &Files.upload(&1, me, uri, %{}, skip_fetching_remote: false)

      assert {:ok, banner} = upload_as.(BannerUploader)
      assert {:ok, _} = upload_as.(ImageUploader)
      assert {:ok, media} = Media.one(id: banner.id)

      # control: the row has the post image's version, and ap_publish_activity sends that file
      assert is_map(media.file.metadata["image:default"])
      post_image_url = Files.permanent_url(ImageUploader, media)
      own_url = Files.permanent_url(BannerUploader, media)
      assert post_image_url != own_url
      assert Files.ap_publish_activity(media)["url"] == post_image_url

      urls = Files.stored_versions_list(media) |> Enum.map(& &1.url)
      assert own_url in urls
      assert post_image_url in urls
      assert length(Enum.uniq(urls)) == length(urls)
    end

    test "a one-version row gives one entry, the one ap_publish_activity sends" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      media = uploaded(IconUploader, 100, 100)

      assert [entry] = Files.stored_versions_list(media)
      out = Files.ap_publish_activity(media)
      assert entry.url == out["url"]
      assert entry.media_type == out["mediaType"]
      assert entry.width == out["width"] and entry.height == out["height"]
      assert entry.size == out["size"]
    end
  end
end
