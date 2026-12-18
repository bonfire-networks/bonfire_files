# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaviconURLTest do
  @moduledoc """
  `FaviconStore.favicon_url/1` is rendered straight into `<img src>`, so for any link it returns a path or `nil`, never a tuple, and never fetches the favicon during the render.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Common.Text
  alias Bonfire.Files.FaviconStore

  @host "favicon-test.local"

  setup do
    cached = "#{FaviconStore.storage_dir()}/#{Text.hash(@host, algorithm: :sha)}"
    clear_cache = fn -> Enum.each([cached, "#{cached}.svg", "#{cached}_none"], &File.rm/1) end
    clear_cache.()
    on_exit(clear_cache)

    {:ok, cached: cached}
  end

  test "a full URL with nothing cached gives a link to fetch it later" do
    assert "/files/favicon?" <> _ = FaviconStore.favicon_url("https://#{@host}/")
  end

  test "a bare host with nothing cached gives a link to fetch it later" do
    assert "/files/favicon?" <> _ = FaviconStore.favicon_url(@host)
  end

  test "a bare host with a cached favicon gives the cached path", %{cached: cached} do
    File.mkdir_p!(FaviconStore.storage_dir())
    File.write!(cached, "")

    assert FaviconStore.favicon_url(@host) == "/" <> cached
  end

  test "a link with no host gives nil" do
    assert FaviconStore.favicon_url("/some/path") == nil
  end
end
