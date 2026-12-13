# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.DeleteVersionsTest do
  @moduledoc """
  Deleting the files of a media deletes its default file and each of its version files (eg. its thumbnail).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.{ImageUploader, Media, VideoUploader}

  defp stored_files(creator),
    do: Path.wildcard("data/uploads/#{creator.id}/**/*") |> Enum.filter(&File.regular?/1)

  if System.find_executable("ffmpegthumbnailer") || System.find_executable("ffmpeg") do
    test "delete_files removes the thumbnail of a video with its file" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      assert {:ok, media} = Files.upload(VideoUploader, creator, video_file())
      assert [_, _] = stored_files(creator)

      Files.delete_files(VideoUploader, media, current_user: creator)

      assert [] = stored_files(creator)
    end

    test "delete_files with no module takes it from a fresh upload's metadata and removes the thumbnail" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      assert {:ok, media} = Files.upload(VideoUploader, creator, video_file())
      assert [_, _] = stored_files(creator)

      # the media as insert returns it, not reloaded
      Files.delete_files(nil, media, current_user: creator)

      assert [] = stored_files(creator)
    end

    test "remote_url with no module gives the URL of a fresh in-memory upload" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      assert {:ok, media} = Files.upload(VideoUploader, creator, video_file())

      # without the stored locator, the URL comes from the module the metadata names
      assert is_binary(Files.remote_url(nil, %{media | file: nil}))
    end
  end

  describe "rows of remote attachments, filled with their files" do
    import Bonfire.Files.RemoteTestServers

    defp link_to(me, uri) do
      url = URI.to_string(uri)

      assert {:ok, row} =
               Files.save_url_as_media(
                 me,
                 url,
                 %{media_type: "image/png", client_name: url},
                 ImageUploader
               )

      row
    end

    setup do
      use_real_http_adapter()
      me = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)
      png = File.read!(Bonfire.Files.Simulation.icon_file().path)
      {:ok, me: me, uri: static_server(:s, "image/png", png)}
    end

    test "deleting the row deletes its stored file", %{me: me, uri: uri} do
      row = link_to(me, uri)
      assert {:ok, filled} = Files.cache_remote(row)
      assert [_] = stored_files(me)

      assert {:ok, _} = Media.hard_delete(ImageUploader, filled, skip_boundary_check: true)
      assert [] = stored_files(me)
    end

    test "two URLs with the same bytes share one stored file: it goes with the last row", %{
      me: me,
      uri: uri
    } do
      first = link_to(me, uri)
      second = link_to(me, %{uri | path: "/other.png"})
      assert {:ok, first} = Files.cache_remote(first)
      assert {:ok, second} = Files.cache_remote(second)
      assert first.file.id == second.file.id
      assert [_] = stored_files(me)

      assert {:ok, _} = Media.hard_delete(ImageUploader, first, skip_boundary_check: true)
      assert [_] = stored_files(me)
      assert File.exists?(Files.local_path(ImageUploader, second))

      assert {:ok, _} = Media.hard_delete(ImageUploader, second, skip_boundary_check: true)
      assert [] = stored_files(me)
    end

    test "a row that a later public post also attaches survives the message's deletion, and goes with the post's",
         %{me: me, uri: uri} do
      other = fake_user!()
      row = link_to(me, uri)
      assert {:ok, row} = Files.cache_remote(row)
      assert [_] = stored_files(me)

      {:ok, message} =
        Bonfire.Messages.send(
          me,
          %{post_content: %{html_body: "a picture for you"}, uploaded_media: [row]},
          [other.id]
        )

      post =
        Bonfire.Posts.Fake.fake_post!(me, "public", %{
          post_content: %{html_body: "the same picture, in public"},
          uploaded_media: [row]
        })

      assert Media.attached_elsewhere?(row, message)
      assert Media.attached_elsewhere?(row, post)

      assert {:ok, _} = Bonfire.Social.Objects.delete(message, current_user: me)

      assert {:ok, %Media{}} = Media.one(id: row.id)
      assert [_] = stored_files(me)
      assert File.exists?(Files.local_path(ImageUploader, row))
      assert Media.attached_elsewhere?(row, nil)

      assert {:ok, _} = Bonfire.Social.Objects.delete(post, current_user: me)

      assert {:error, :not_found} = Media.one(id: row.id)
      assert [] = stored_files(me)
    end

    test "control: deleting a row that is still a link touches no storage", %{me: me, uri: uri} do
      row = link_to(me, uri)

      assert {:ok, _} = Media.hard_delete(ImageUploader, row, skip_boundary_check: true)
      assert [] = stored_files(me)
    end
  end

  test "delete_files on a bare locator deletes its file and returns" do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
    assert {:ok, media} = Files.upload(ImageUploader, creator, image_file())
    assert [_] = stored_files(creator)
    locator = media.file

    # a hang would be the bug, so it must not block the suite
    task = Task.async(fn -> Files.delete_files(nil, locator, skip_boundary_check: true) end)
    assert {:ok, _} = Task.yield(task, 2_000) || Task.shutdown(task)

    assert [] = stored_files(creator)
  end

  describe "a stored file that two Media hold (the same bytes uploaded twice)" do
    defp shared_pair do
      a_user = fake_user!()
      b_user = fake_user!()

      on_exit(fn ->
        File.rm_rf!("data/uploads/#{a_user.id}")
        File.rm_rf!("data/uploads/#{b_user.id}")
      end)

      assert {:ok, a} = Files.upload(ImageUploader, a_user, image_with_exif_file())
      assert {:ok, b} = Files.upload(ImageUploader, b_user, image_with_exif_file())
      assert a.file.id == b.file.id
      {a_user, a, b_user, b}
    end

    test "deleting one Media keeps the file for the other, deleting the last removes it" do
      {a_user, a, _b_user, b} = shared_pair()
      assert [_] = stored_files(a_user)

      assert {:ok, _} = Media.hard_delete(ImageUploader, a, skip_boundary_check: true)

      assert [_] = stored_files(a_user)
      assert File.exists?(Files.local_path(ImageUploader, b))

      assert {:ok, _} = Media.hard_delete(ImageUploader, b, skip_boundary_check: true)

      assert [] = stored_files(a_user)
    end

    test "a definition added through one row is on both rows: deleting one keeps every file, deleting the last leaves none" do
      {a_user, a, b_user, b} = shared_pair()

      # a stored file (142 x 142) that fits the icon is the icon as it is, and not stored again (`AddedVersions`): an icon box under its size makes the icon a file of its own
      Process.put([:bonfire_files, Bonfire.Files, :max_sizes, :icon, :size], 100)
      assert {:ok, _} = Bonfire.Files.AddedVersions.add(a, Bonfire.Files.IconUploader)
      assert [_, _] = stored_files(a_user)
      assert [] = stored_files(b_user)

      assert {:ok, a} = Media.one(id: a.id)
      assert {:ok, b} = Media.one(id: b.id)
      assert is_map(b.file.metadata["icon:default"])

      assert {:ok, _} = Media.hard_delete(ImageUploader, a, skip_boundary_check: true)
      assert [_, _] = stored_files(a_user)

      assert {:ok, _} = Media.hard_delete(ImageUploader, b, skip_boundary_check: true)
      assert [] = stored_files(a_user)
    end

    test "deleting the one that was uploaded second leaves the file, too" do
      {a_user, a, _b_user, b} = shared_pair()

      assert {:ok, _} = Media.hard_delete(ImageUploader, b, skip_boundary_check: true)
      assert [_] = stored_files(a_user)
      assert File.exists?(Files.local_path(ImageUploader, a))

      assert {:ok, _} = Media.hard_delete(ImageUploader, a, skip_boundary_check: true)
      assert [] = stored_files(a_user)
    end

    test "soft-deleting one Media leaves the file, as it does for a Media of its own" do
      {a_user, a, _b_user, b} = shared_pair()

      assert {:ok, _} = Media.soft_delete(a)

      assert [_] = stored_files(a_user)
      assert File.exists?(Files.local_path(ImageUploader, b))
    end

    if System.find_executable("ffmpegthumbnailer") || System.find_executable("ffmpeg") do
      test "the thumbnail of a shared video follows the same rule" do
        a_user = fake_user!()
        b_user = fake_user!()

        on_exit(fn ->
          File.rm_rf!("data/uploads/#{a_user.id}")
          File.rm_rf!("data/uploads/#{b_user.id}")
        end)

        assert {:ok, a} = Files.upload(VideoUploader, a_user, video_file())
        assert {:ok, b} = Files.upload(VideoUploader, b_user, video_file())
        assert a.file.id == b.file.id
        assert [_, _] = stored_files(a_user)

        assert {:ok, _} = Media.hard_delete(VideoUploader, a, skip_boundary_check: true)
        assert [_, _] = stored_files(a_user)

        assert {:ok, _} = Media.hard_delete(VideoUploader, b, skip_boundary_check: true)
        assert [] = stored_files(a_user)
      end
    end

    test "control: a Media with no hash and a file of its own is deleted with its file" do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      assert {:ok, media} = Files.upload(ImageUploader, creator, image_file())

      Bonfire.Common.Config.repo().update_all(
        Ecto.Query.from(m in Media, where: m.id == ^media.id),
        set: [metadata: %{"module" => to_string(ImageUploader)}]
      )

      assert [_] = stored_files(creator)
      assert {:ok, _} = Media.hard_delete(ImageUploader, media, skip_boundary_check: true)
      assert [] = stored_files(creator)
    end

    test "the index on the stored file exists" do
      assert %{rows: [[indexdef]]} =
               Bonfire.Common.Config.repo().query!(
                 "SELECT indexdef FROM pg_indexes WHERE indexname = 'bonfire_files_media_file_index'"
               )

      assert indexdef =~ "storage"
      assert indexdef =~ "id"
    end
  end

  test "delete_files removes the file of a media with no version in its metadata" do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
    assert {:ok, media} = Files.upload(ImageUploader, creator, image_file())
    assert [_] = stored_files(creator)

    Files.delete_files(ImageUploader, media, current_user: creator)

    assert [] = stored_files(creator)
  end

  describe "the versions a definition does not list (`max`, the added definitions)" do
    # the upload is resized by an image tool (or kept whole, when it is small), and its stored size read by one
    @describetag :image_tool
    alias Bonfire.Files.IconUploader

    defp built_png(width, height, name) do
      path = Bonfire.Files.TestImages.solid_png!(width, height, color: {10, 120, 200})
      on_exit(fn -> File.rm(path) end)
      %{path: path, filename: name}
    end

    setup do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      {:ok, creator: creator}
    end

    test "delete_files removes the default file and the `max` file of a row", %{creator: creator} do
      assert {:ok, media} = Files.upload(ImageUploader, creator, built_png(4000, 3000, "big.png"))
      assert [_, _] = stored_files(creator)

      Files.delete_files(ImageUploader, media, current_user: creator)

      assert [] = stored_files(creator)
    end

    test "a `max` that is the default file (a small upload) is stored once and deleted once", %{
      creator: creator
    } do
      assert {:ok, media} = Files.upload(ImageUploader, creator, built_png(300, 200, "small.png"))
      assert [_] = stored_files(creator)
      assert media.file.metadata["max"]["id"] == media.file.id

      Files.delete_files(ImageUploader, media, current_user: creator)

      assert [] = stored_files(creator)
    end

    test "a version of another definition on the row is deleted with it", %{creator: creator} do
      assert {:ok, image} = Files.upload(ImageUploader, creator, built_png(500, 400, "a.png"))
      assert {:ok, icon} = Files.upload(IconUploader, creator, built_png(300, 300, "b.png"))
      icon_path = Files.local_path(nil, icon)
      assert File.exists?(icon_path)

      # the icon's file listed under the image row, as a definition added to it leaves it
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

      Files.delete_files(ImageUploader, hand, current_user: creator)

      refute File.exists?(icon_path)
      refute File.exists?(Files.local_path(nil, image))
    end

    test "a soft delete keeps every file", %{creator: creator} do
      assert {:ok, media} = Files.upload(ImageUploader, creator, built_png(4000, 3000, "big.png"))
      assert [_, _] = stored_files(creator)

      assert {:ok, _} = Media.soft_delete(media)

      assert [_, _] = stored_files(creator)
    end
  end

  describe "an image upload on a host without the Image library" do
    setup do
      creator = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
      Process.put([:bonfire_files, :choose_executable, Image], false)
      {:ok, creator: creator}
    end

    test "without the Image library, an upload stores one file when max would equal the default",
         %{creator: creator} do
      assert {:ok, media} = Files.upload(ImageUploader, creator, icon_file())

      assert [_] = stored_files(creator)
      assert media.file.metadata["max"]["id"] == media.file.id
    end

    # with no tool to resize either, the upload is refused (`:no_image_tool`): the sizes are unknown here while the resize tools still work
    test "when no tool can read the size of an image, max is the default file", %{
      creator: creator
    } do
      for tool <- ["vipsheader", "identify"],
          do: Process.put([:bonfire_files, :choose_executable, tool], false)

      assert {:ok, media} = Files.upload(ImageUploader, creator, image_file())

      assert [_] = stored_files(creator)
      assert media.file.metadata["max"]["id"] == media.file.id

      Files.delete_files(ImageUploader, media, current_user: creator)
      assert [] = stored_files(creator)
    end
  end
end
