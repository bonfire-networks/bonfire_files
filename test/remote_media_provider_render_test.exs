# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteMediaProviderRenderTest do
  @moduledoc """
  Once a media provider holds a remote image (its hold turned `:ok`, see `Bonfire.Files.Fasp.check_hold/1`), the row has a file and a page shows an `<img>` of the provider's URL, not of the origin.

  The provider is mocked with signed answers (`Bonfire.Files.TestFaspProvider`); the URL is built in the test process first, as the page's own process has no mock. That a row still pending shows as a link to its origin is `Bonfire.Files.RemoteMedia.mark_pending/2`'s, unchanged (see remote_media_cache_test.exs): only a remote object's media is marked, so this test uses a local post.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  import Bonfire.UI.Common.Testing.Helpers, only: [conn: 1, wait_async: 1]
  import PhoenixTest

  @endpoint Application.compile_env!(:bonfire, :endpoint_module)

  alias Bonfire.Common.Config
  alias Bonfire.Files.RemoteMediaPresets
  alias Bonfire.Files.TestFaspProvider, as: Provider
  alias Bonfire.Posts

  setup do
    Config.put([RemoteMediaPresets, :preset], :default)
    Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})
    Bonfire.Common.Cache.remove_group(:lists)

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    account = fake_account!()
    me = fake_user!(account)
    {:ok, Map.merge(Provider.register!(), %{conn: conn(user: me, account: account), me: me})}
  end

  test "a post's remote image the provider holds shows as an <img> of the provider's URL",
       %{conn: conn, me: me} = ctx do
    row = Provider.hotlink(me, "a")

    {:ok, post} =
      Posts.publish(
        current_user: me,
        post_attrs: %{post_content: %{html_body: "a remote image"}, uploaded_media: [row]},
        boundary: "public"
      )

    {_row, hold} = Provider.held!(ctx, me, row)
    Provider.mock!(ctx, media: %{"status" => "ok"})
    assert {:ok, %{status: :ok}} = Bonfire.Files.Fasp.check_hold(hold)

    # the URL is built (and the provider's namespace cached) here, where the mock is
    assert {:ok, media} = Bonfire.Files.Media.one(id: row.id)
    refute Bonfire.Files.RemoteMedia.needs_file?(media)
    assert url = Bonfire.Files.remote_url(nil, media)
    assert url =~ "/rms/v0/p/ns1/#{hold.request_id}/"

    conn
    |> visit("/discussion/#{post.id}")
    |> wait_async()
    |> assert_has("[data-src='#{url}']")
    |> refute_has("[data-src='#{row.path}']")
    |> refute_has("a[href='#{row.path}']")
  end
end
