# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Test.FileErrors do
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files.VideoUploader
  alias Bonfire.Files.Definition
  alias Bonfire.Common.Simulation
  alias Bonfire.Files

  alias Bonfire.Files.DocumentUploader
  alias Bonfire.Files.IconUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.Media

  describe "file size check" do
    setup do
      Process.put([:bonfire_files, :max_user_images_file_size], 0.0001)
      on_exit(fn -> Process.delete([:bonfire_files, :max_user_images_file_size]) end)
    end

    test "file is too big" do
      {:error, %Bonfire.Fail{message: message, code: code}} =
        Files.upload(ImageUploader, fake_user!(), icon_file())

      assert message == "This file exceeds the maximum upload size of 100 B"
      assert code == :file_too_large
    end
  end

  describe "media type check" do
    test "file is wrong media type" do
      {:error, %Bonfire.Fail{message: message, code: code}} =
        Files.upload(VideoUploader, fake_user!(), icon_file())

      assert message == "Files with the format of image/png are not allowed"
      assert code == :file_type_not_allowed
    end
  end

  describe "missing tool" do
    test "an upload that needs a tool that is not installed is refused saying so" do
      # chosen as present, but the executable is not there: what a missing tool looks like once a transformation runs it
      Process.put([:bonfire_files, :choose_executable, "ffmpeg"], "no_such_ffmpeg_here")
      path = Path.expand("fixtures/gps/gps.mp4", __DIR__)

      assert {:error, %Bonfire.Fail{message: message}} =
               Files.upload(VideoUploader, fake_user!(), %{path: path, filename: "gps.mp4"})

      assert message == "A tool needed to process the file is not installed"
    end
  end

  describe "storage lookup" do
    test "an unknown storage says which ones are available" do
      # `ImageUploader` takes its storages as an `{m, f, a}` tuple, not a keyword list
      error =
        assert_raise RuntimeError, fn ->
          ImageUploader.store(%Entrepot.Locator{id: "fake"}, :wrong, [])
        end

      assert error.message =~ "wrong not found"
      assert error.message =~ ":cache"
      assert error.message =~ ":store"
    end
  end
end
