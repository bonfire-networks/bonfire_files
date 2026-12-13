# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.PendingLinkProviderTest do
  @moduledoc """
  A remote file that is not stored yet shows as a link. When a media provider is to store it (`:fasp_cache`) the link is our `/files/redir/remote/<media id>` URL, so that following it runs the check of the provider and lands on its copy (the origin is contacted only on a click); when this instance is to store it (`:local_cache`) the link is the origin's.

  Both places that show a pending row as a link are tested: the body of a post (`Bonfire.Files.InlineMedia.split/3`) and the media of an activity (`Bonfire.UI.Social.Activity.MediaLive`). The provider is mocked with signed answers (`Bonfire.Files.TestFaspProvider`).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Bonfire.Common.Config
  alias Bonfire.Files.{InlineMedia, RemoteMedia, RemoteMediaPresets}
  alias Bonfire.Files.TestFaspProvider, as: Provider

  setup do
    Config.put([RemoteMediaPresets, :preset], :default)
    Bonfire.Common.Cache.remove_group(:lists)

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    ctx = Map.put(Provider.register!(), :me, fake_user!())
    Provider.mock!(ctx)
    {:ok, ctx}
  end

  defp pending(ctx, kind) do
    Config.put([RemoteMediaPresets, :values], %{public_image: kind})
    row = Provider.hotlink(ctx.me, "p")
    marked = RemoteMedia.mark_pending(row, :public)
    assert RemoteMedia.pending?(marked)
    marked
  end

  defp html_of(split), do: for({:html, h} <- split.parts, into: "", do: h)

  defp body_of(row), do: ~s(<p>see <img src="#{row.path}" alt="a cat"/> here</p>)

  describe "the body of a post" do
    test "links to our redir URL for a row the provider is to store", ctx do
      row = pending(ctx, :fasp_cache)
      html = html_of(InlineMedia.split([row], body_of(row)))

      assert html =~ ~s(href="/files/redir/remote/#{row.id}")
      refute html =~ ~s(href="#{row.path}")
      refute html =~ "<img"
    end

    test "links to the origin for a row this instance is to store", ctx do
      row = pending(ctx, :local_cache)
      html = html_of(InlineMedia.split([row], body_of(row)))

      assert html =~ ~s(href="#{row.path}")
      refute html =~ "/files/redir/remote/"
    end

    test "a markdown body's image links the same way", ctx do
      row = pending(ctx, :fasp_cache)

      html =
        InlineMedia.split([row], "see ![a cat](#{row.path}) here") |> html_of()

      assert html =~ ~s(<a href="/files/redir/remote/#{row.id}">a cat</a>)
      refute html =~ row.path
    end
  end

  describe "the media of an activity" do
    defp media_html(row) do
      render_component(&Bonfire.UI.Social.Activity.MediaLive.render/1, %{
        media: [row],
        showing_within: :feed,
        parent_id: "pending-link-test",
        __context__: %{}
      })
    end

    test "links to our redir URL for a row the provider is to store", ctx do
      row = pending(ctx, :fasp_cache)
      html = media_html(row)

      assert html =~ ~s(href="/files/redir/remote/#{row.id}")
      refute html =~ ~s(href="#{row.path}")
    end

    test "links to the origin for a row this instance is to store", ctx do
      row = pending(ctx, :local_cache)
      html = media_html(row)

      assert html =~ ~s(href="#{row.path}")
      refute html =~ "/files/redir/remote/"
    end
  end
end
