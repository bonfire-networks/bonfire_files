# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspFederateOriginTest do
  @moduledoc """
  A received image the media provider holds is shown from the provider's URL, but what we federate (an `attachment`, the sizes list, the URL placed in a body, a link) keeps the origin's URL: the provider's is ours to show, not a URL to hand to other servers.

  The provider is mocked with signed answers (`Bonfire.Files.TestFaspProvider`), at HTTP only.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  alias Bonfire.Files
  alias Bonfire.Files.TestFaspProvider, as: Provider

  setup do
    me = fake_user!()
    {:ok, Map.merge(Provider.register!(), %{me: me})}
  end

  defp held_row(ctx) do
    row = Provider.hotlink(ctx.me, "a")
    {_row, hold} = Provider.held!(ctx, ctx.me, row)
    Provider.mock!(ctx, media: %{"status" => "ok"})
    assert {:ok, %{status: :ok}} = Bonfire.Files.Fasp.check_hold(hold)
    assert {:ok, media} = Files.Media.one(id: row.id)
    {media, hold}
  end

  test "the page's URL is the provider's, so the cases below are not the origin by default",
       ctx do
    {media, hold} = held_row(ctx)
    assert Files.remote_url(nil, media) =~ "/rms/v0/p/ns1/#{hold.request_id}/"
  end

  test "ap_publish_activity keeps the origin URL of a held received image", ctx do
    {media, _hold} = held_row(ctx)
    assert %{"url" => url} = Files.ap_publish_activity(media)
    assert url == media.path
  end

  test "stored_versions_list keeps the origin URL", ctx do
    {media, _hold} = held_row(ctx)
    assert [%{url: url}] = Files.stored_versions_list(media)
    assert url == media.path
  end

  test "inline_url (the URL placed in a body) keeps the origin URL", ctx do
    {media, _hold} = held_row(ctx)
    assert Files.inline_url(media) == media.path
  end

  test "ap_publish_link keeps the origin URL", ctx do
    {media, _hold} = held_row(ctx)
    assert %{"href" => href} = Files.ap_publish_link(media)
    assert href == media.path
  end

  test "control: our own upload still federates its permanent /files/redir URL", ctx do
    %{me: me} = ctx
    on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)
    path = Path.expand("fixtures/150.png", __DIR__)

    assert {:ok, media} =
             Files.upload(Bonfire.Files.ImageUploader, me, %{path: path, filename: "150.png"})

    assert {:ok, media} = Files.Media.one(id: media.id)
    assert %{"url" => url} = Files.ap_publish_activity(media)
    assert url =~ "/files/redir/"
  end
end
