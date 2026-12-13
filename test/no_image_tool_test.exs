# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.NoImageToolTest do
  @moduledoc """
  An image upload is refused when no tool can resize it, including in a test run on CI.

  Not async: the test sets the `CI` environment variable, which every process reads.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.ImageUploader

  setup do
    creator = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)

    for tool <- [Image, "vipsthumbnail", "convert", "magick"],
        do: Process.put([:bonfire_files, :choose_executable, tool], false)

    # an image at or under the serving size is stored as it is, with no tool needed (see `keep_original_test.exs`): this file is over a tiny serving size, so it needs a tool to be resized, and the upload limit stays 1 MB
    Process.put([:bonfire_files, :max_image_serving_size], 0.00001)
    Process.put([:bonfire_files, :image_upload_ratio], 100_000)

    {:ok, creator: creator}
  end

  test "with no resize tool, an image upload is refused with `:no_image_tool`, also when `CI` is set",
       %{creator: creator} do
    ci = System.get_env("CI")
    System.put_env("CI", "true")

    on_exit(fn ->
      if ci, do: System.put_env("CI", ci), else: System.delete_env("CI")
    end)

    assert {:error, %Bonfire.Fail{code: :no_image_tool}} =
             Files.upload(ImageUploader, creator, icon_file())
  end
end
