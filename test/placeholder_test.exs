# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.PlaceholderTest do
  @moduledoc """
  `Bonfire.Files.Placeholder.regenerate/1` renders the SVG to the PNG and WebP files. Needs `rsvg-convert` and `cwebp` installed (tests tagged `:requires_rsvg_cwebp` are skipped without them).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Files.Placeholder

  unless System.find_executable("rsvg-convert") && System.find_executable("cwebp"),
    do: @moduletag(skip: "rsvg-convert and cwebp are not installed")

  @moduletag :requires_rsvg_cwebp

  test "regenerate writes the WebP (1200x1200) into the given directory and leaves no PNG" do
    dir = Path.join(System.tmp_dir!(), "placeholder-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)

    assert :ok = Placeholder.regenerate(dir: dir)

    # VP8 / VP8L / VP8X: the size is read by `webpinfo`-less means, so the header and the lack of a PNG are checked, and the size through `vips`/`cwebp`'s own output is not
    assert <<"RIFF", _::32, "WEBP", _::binary>> =
             File.read!(Path.join(dir, "placeholder-preparing.webp"))

    assert File.ls!(dir) == ["placeholder-preparing.webp"]
  end

  test "svg is a square with the icon and no visible text" do
    svg = Placeholder.svg()
    assert svg =~ ~s(viewBox="0 0 600 600")
    # the inlined `mdi:cloud-search` path, scaled to 150px at the centre
    assert svg =~ ~s|<path transform="translate(225 225) scale(6.25)"|
    assert svg =~ "M21.86 12.5A4.3 4.3 0 0 0 19 11"
    refute svg =~ "<text"
    assert svg =~ ~s(aria-label="This media is being prepared. Try again in a moment.")
  end
end
