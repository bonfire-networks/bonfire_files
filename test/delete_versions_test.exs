# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.DeleteVersionsTest do
  @moduledoc """
  Deleting the files of a media deletes its default file and each of its version files (eg. its thumbnail).
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.{ImageUploader, VideoUploader}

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

  test "delete_files removes the file of a media with no version in its metadata" do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)
    assert {:ok, media} = Files.upload(ImageUploader, creator, image_file())
    assert [_] = stored_files(creator)

    Files.delete_files(ImageUploader, media, current_user: creator)

    assert [] = stored_files(creator)
  end
end
