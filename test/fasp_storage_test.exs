# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspStorageTest do
  @moduledoc """
  `Bonfire.Files.FaspStorage`: the Entrepot storage of a file a media provider holds. A Media row whose `file` is a locator for it (the id being the hold's `request_id`) gets the provider's signed URL from the URL helpers and from `/files/redir`, and the file is read from the provider.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  use Oban.Testing, repo: Bonfire.Common.Repo

  import Bonfire.Common.Config, only: [repo: 0]
  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2]
  @endpoint Application.compile_env!(:bonfire, :endpoint_module)

  alias Bonfire.Common.Config
  alias Bonfire.Files
  alias Bonfire.Files.{FaspStorage, Media, RemoteMediaPresets}
  alias Bonfire.Files.TestFaspProvider, as: Provider

  setup do
    Config.put([RemoteMediaPresets, :preset], :default)
    Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})
    Bonfire.Common.Cache.remove_group(:lists)
    Process.put([:bonfire_files, :redir_storages], %{"remote" => :lookup})

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    ctx = Map.put(Provider.register!(), :me, fake_user!())
    {row, hold} = Provider.held!(ctx, ctx.me)

    # what the hold turning :ok does to its row (step 5 of the plan does it for real)
    locator = %Entrepot.Locator{storage: FaspStorage, id: "#{hold.peer_id}/#{hold.request_id}"}
    media = row |> Ecto.Changeset.change(file: locator) |> repo().update!()

    {:ok, Map.merge(ctx, %{row: media, hold: hold})}
  end

  # the URL the builder gives for the stored peer, as `ns1`'s namespace
  defp expected_url(ctx, ext \\ "png") do
    peer =
      ctx.peer.local_id
      |> Bonfire.Fasp.Peer.get(:client)
      |> Bonfire.Fasp.Peer.to_fasp()

    Fasp.Media.PublicUrl.build(peer, "ns1", ctx.hold.request_id, ext)
  end

  # the locator's id: the provider's AP Peer id, then the hold's request id
  defp locator_id(ctx), do: "#{ctx.hold.peer_id}/#{ctx.hold.request_id}"

  defp redir_path(ctx),
    do: "/files/redir/remote/data/uploads/#{ctx.me.id}/images/#{ctx.row.id}.png"

  test "`url` is the provider's public URL: the namespace, the hold's id, the media's own extension",
       ctx do
    Provider.mock!(ctx)

    assert FaspStorage.url(locator_id(ctx), []) == expected_url(ctx)
    assert expected_url(ctx) =~ "/rms/v0/p/ns1/#{ctx.hold.request_id}/"
    assert String.ends_with?(expected_url(ctx), ".png")
  end

  test "the namespace is asked once per provider, not on every call", ctx do
    Provider.mock!(ctx)

    FaspStorage.url(locator_id(ctx), [])
    FaspStorage.url(locator_id(ctx), [])

    assert_received :namespace_request
    refute_received :namespace_request
  end

  test "no URL when the namespace can't be had, or the id belongs to no hold", ctx do
    Provider.mock!(ctx, namespace: :error)
    assert FaspStorage.url(locator_id(ctx), []) == nil

    Provider.mock!(ctx)
    assert FaspStorage.url("no-such-request", []) == nil
  end

  test "the URL helpers resolve a row with such a locator, permanent or not", ctx do
    Provider.mock!(ctx)
    url = expected_url(ctx)

    assert Files.remote_url(nil, ctx.row) == url
    assert Files.remote_url(nil, ctx.row, :default, permanent: true) == url
    # what is placed in a body is the origin's URL, see fasp_federate_origin_test.exs
    assert Files.inline_url(ctx.row) == ctx.row.path
  end

  test "/files/redir redirects such a row to the provider's URL, not to its origin", ctx do
    Provider.mock!(ctx)

    conn = get(build_conn(), redir_path(ctx))

    assert conn.status == 302
    assert List.first(get_resp_header(conn, "location")) == expected_url(ctx)
    refute List.first(get_resp_header(conn, "location")) == ctx.row.path
  end

  test "`read` fetches the file from the provider's URL", ctx do
    Provider.mock!(ctx)

    assert {:ok, "the file's bytes"} = FaspStorage.read(locator_id(ctx), [])
    assert_received {:file_request, url}
    assert url == expected_url(ctx)
  end

  test "`read` is an error when there is no URL", ctx do
    Provider.mock!(ctx, namespace: :error)
    assert {:error, _} = FaspStorage.read(locator_id(ctx), [])
  end

  test "`put` is an error that says the provider fetches the files itself" do
    assert {:error, message} = FaspStorage.put(%{}, [])
    assert message =~ "provider"
  end

  test "the row is stored: Media.one returns the locator", ctx do
    assert {:ok, %Media{file: %Entrepot.Locator{id: id}}} = Media.one(id: ctx.row.id)
    assert id == "#{ctx.hold.peer_id}/#{ctx.hold.request_id}"
  end

  test "two providers that issue the same request id each answer with their own URL", ctx do
    # another host: a host is one AP Peer, so a second provider on the same host would be the same peer
    other = Provider.register!("https://fasp2.example.com/fasp")
    Provider.mock!([ctx, other])

    # two media rows, each held by one provider under the same request id
    row1 = Provider.hotlink(ctx.me, "b")
    row2 = Provider.hotlink(ctx.me, "c")
    request_id = "same-#{System.unique_integer([:positive])}"

    for {row, peer} <- [{row1, ctx.peer}, {row2, other.peer}] do
      assert {:ok, _} =
               %{id: row.id, peer_id: peer.local_id, request_id: request_id, status: :ok}
               |> Bonfire.Files.Hold.changeset()
               |> repo().insert()
    end

    id_of = fn peer -> "#{peer.local_id}/#{request_id}" end

    assert url1 = FaspStorage.url(id_of.(ctx.peer), [])
    assert url2 = FaspStorage.url(id_of.(other.peer), [])
    assert String.starts_with?(url1, Provider.base() <> "/rms/v0/p/ns1/#{request_id}/")
    assert String.starts_with?(url2, "https://fasp2.example.com/fasp/rms/v0/p/ns1/#{request_id}/")

    # an id that does not name its provider is not supported
    assert FaspStorage.url(request_id, []) == nil
  end
end
