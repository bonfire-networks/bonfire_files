# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.TestImagesTest do
  @moduledoc "The PNG images that tests build with no image library or tool are valid files of the size and colour asked for. An image tool reads the sizes, so where none is installed the size checks can't pass."
  use ExUnit.Case, async: true
  @moduletag :backend

  alias Bonfire.Files.TestImages
  alias Bonfire.Files.MediaEdit

  describe "a solid colour PNG" do
    # the size is read back by `MediaEdit.dimensions/1`, which needs the `Image` library or an image tool
    @tag :image_tool
    test "is written to a temporary file that an image tool reads at the size asked for" do
      path = TestImages.solid_png!(1200, 1600)
      on_exit(fn -> File.rm(path) end)

      assert Path.extname(path) == ".png"
      assert <<137, 80, 78, 71, 13, 10, 26, 10, _::binary>> = File.read!(path)
      assert MediaEdit.dimensions(path) == {1200, 1600}
    end

    test "has the same bytes in memory as in its file" do
      path = TestImages.solid_png!(40, 30, color: {200, 80, 40})
      on_exit(fn -> File.rm(path) end)

      assert File.read!(path) == TestImages.solid_png(40, 30, color: {200, 80, 40})
    end

    test "has different bytes for different colours, and the same bytes for the same colour" do
      assert TestImages.solid_png(40, 30, color: {10, 120, 200}) ==
               TestImages.solid_png(40, 30, color: {10, 120, 200})

      refute TestImages.solid_png(40, 30, color: {10, 120, 200}) ==
               TestImages.solid_png(40, 30, color: {10, 120, 201})
    end

    test "gives each call its own file" do
      first = TestImages.solid_png!(10, 10)
      second = TestImages.solid_png!(10, 10)
      on_exit(fn -> Enum.each([first, second], &File.rm/1) end)

      refute first == second
    end
  end

  describe "the huge PNG for pixel cap tests" do
    # the size is read back by `MediaEdit.dimensions/1`, which needs the `Image` library or an image tool
    @tag :image_tool
    test "declares 30000 x 30000 pixels" do
      path = Path.join(System.tmp_dir!(), "huge_#{System.unique_integer([:positive])}.png")
      File.write!(path, TestImages.huge_png())
      on_exit(fn -> File.rm(path) end)

      assert MediaEdit.dimensions(path) == {30_000, 30_000}
    end
  end
end
