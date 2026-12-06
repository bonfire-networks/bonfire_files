# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.VersionsStoredTest do
  @moduledoc """
  An upload whose definition has 2 versions stores both, each named `<id>.<extension>`: the file as it is, and its thumbnail.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.VideoUploader

  if System.find_executable("ffmpegthumbnailer") || System.find_executable("ffmpeg") do
    test "a video is stored with its thumbnail, as <id>.<ext> each" do
      creator = fake_user!()

      assert {:ok, upload} = Files.upload(VideoUploader, creator, video_file())

      stored = Path.wildcard("data/uploads/#{creator.id}/**/*") |> Enum.filter(&File.regular?/1)
      names = stored |> Enum.map(&Path.basename/1) |> Enum.sort()
      assert [_, _] = names, inspect(names)

      assert [thumbnail, video] = Enum.sort_by(names, &(Path.extname(&1) == ".mp4"))
      assert Path.extname(video) == ".mp4"
      assert Path.extname(thumbnail) in [".jpg", ".png", ".webp"]
      assert Path.rootname(thumbnail) == Path.rootname(video)
      assert Path.basename(upload.path) == video
    end
  end
end
