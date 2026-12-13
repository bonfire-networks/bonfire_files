# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.PlaceholderPreviewTest do
  @moduledoc """
  `/files/placeholder/preparing` shows the image `/files/redir` answers while a media provider has not got a file yet: the same function picks it by `Accept`, `?format=svg|webp|png` forces one. It is public, and has no `Retry-After` (nothing is being waited for).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2, put_req_header: 3]
  @endpoint Application.compile_env!(:bonfire, :endpoint_module)

  @path "/files/placeholder/preparing"

  defp header(conn, name), do: List.first(get_resp_header(conn, name))

  # where the WebP is served from (a digest applies in prod)
  defp webp_url, do: Bonfire.Common.URIs.static_path("/images/placeholder-preparing.webp")

  defp assert_webp_redirect(conn) do
    assert conn.status in [302, 307]
    assert header(conn, "location") == webp_url()
    assert header(conn, "vary") =~ "accept"
    assert header(conn, "cache-control") =~ ~r/max-age=\d+/
    assert header(conn, "retry-after") == nil
  end

  test "a browser asking for SVG gets the generated SVG, with no Retry-After" do
    conn = build_conn() |> put_req_header("accept", "image/svg+xml,*/*") |> get(@path)

    assert conn.status == 200
    assert header(conn, "content-type") =~ "image/svg+xml"
    assert conn.resp_body =~ "<svg"
    assert header(conn, "vary") =~ "accept"
    assert header(conn, "retry-after") == nil

    # the icon, and the text only as the description
    assert conn.resp_body =~ "<path"
    refute conn.resp_body =~ "<text"
    assert conn.resp_body =~ ~s(aria-label="This media is being prepared. Try again in a moment.")
  end

  test "another client gets the WebP, whatever else its Accept says" do
    for accept <- [nil, "image/png", "*/*"] do
      conn = if accept, do: put_req_header(build_conn(), "accept", accept), else: build_conn()
      conn = get(conn, @path)

      assert_webp_redirect(conn)
    end
  end

  test "?format=svg forces the SVG whatever Accept says" do
    conn = build_conn() |> put_req_header("accept", "image/png") |> get(@path <> "?format=svg")

    assert header(conn, "content-type") =~ "image/svg+xml"
    assert conn.resp_body =~ "<svg"
  end

  test "?format=webp forces the WebP" do
    conn =
      build_conn() |> put_req_header("accept", "image/svg+xml") |> get(@path <> "?format=webp")

    assert_webp_redirect(conn)
  end

  # the test endpoint serves `priv/static`, which the asset build fills from bonfire_ui_common's `assets/static` (`yarn prepare.static`): without that build the file is not there, so this is skipped
  test "the static URL the WebP redirects to is served as image/webp" do
    built? =
      :bonfire_ui_common
      |> :code.lib_dir()
      |> to_string()
      |> Path.join("priv/static/images/placeholder-preparing.webp")
      |> File.exists?()

    if built? do
      conn = get(build_conn(), webp_url())

      assert conn.status == 200
      assert header(conn, "content-type") =~ "image/webp"
      assert <<"RIFF", _::32, "WEBP", _::binary>> = conn.resp_body
    else
      IO.puts(
        "skipped: priv/static/images/placeholder-preparing.webp is not built (yarn prepare.static)"
      )
    end
  end

  test "an unknown format (png, bmp) falls back to Accept" do
    for format <- ["png", "bmp"] do
      assert_webp_redirect(get(build_conn(), @path <> "?format=#{format}"))

      conn =
        build_conn()
        |> put_req_header("accept", "image/svg+xml")
        |> get(@path <> "?format=#{format}")

      assert header(conn, "content-type") =~ "image/svg+xml"
    end
  end
end
