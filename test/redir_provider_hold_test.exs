# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RedirProviderHoldTest do
  @moduledoc """
  `/files/redir/<lookup storage>/<media id>` for a row that a media provider was asked to store: the redirect checks the hold on demand (cached, so debounced), and while the provider has not got it yet answers by the kind's `fallback_<kind>` knob: the origin with a short cache, or a placeholder image saying the media is being prepared, with `Retry-After` and a short cache. It never sends the origin otherwise.

  The provider is mocked with signed answers (`Tesla.Mock`, see `Bonfire.Files.TestFaspProvider`).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  use Oban.Testing, repo: Bonfire.Common.Repo

  import Bonfire.Common.Config, only: [repo: 0]
  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Plug.Conn, only: [get_resp_header: 2]
  @endpoint Application.compile_env!(:bonfire, :endpoint_module)

  alias Bonfire.Common.Config
  alias Bonfire.Files.{Hold, Media, RemoteMediaPresets, RemoteMediaWorker}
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
    {:ok, Map.merge(ctx, %{row: row, hold: hold})}
  end

  defp provider!(ctx, answer, opts \\ []),
    do: Provider.mock!(ctx, Keyword.put(opts, :media, answer))

  defp origin_only(ctx),
    do:
      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        fallback_image: :origin
      })
      |> then(fn _ -> ctx end)

  defp redir(ctx, accept \\ nil) do
    conn =
      if accept, do: Plug.Conn.put_req_header(build_conn(), "accept", accept), else: build_conn()

    get(conn, "/files/redir/remote/data/uploads/#{ctx.me.id}/images/#{ctx.row.id}.png")
  end

  defp location(conn), do: List.first(get_resp_header(conn, "location"))
  defp header(conn, name), do: List.first(get_resp_header(conn, name))

  defp reload_hold(ctx), do: repo().get_by(Hold, id: ctx.row.id, peer_id: ctx.hold.peer_id)

  defp requests(acc \\ 0) do
    receive do
      {:media_request, _} -> requests(acc + 1)
    after
      0 -> acc
    end
  end

  describe "while the provider has not got it (the hold is enqueued)" do
    test "with fallback :origin the origin is the answer, with a short cache, and the provider is asked once",
         ctx do
      origin_only(ctx)
      provider!(ctx, %{"status" => "enqueued"})

      conn = redir(ctx)

      assert conn.status == 302
      assert location(conn) == ctx.row.path
      assert header(conn, "cache-control") =~ ~r/max-age=\d+/
      assert %Hold{status: :enqueued} = reload_hold(ctx)
      assert requests() == 1

      # the second request within the cache time makes no request
      assert location(redir(ctx)) == ctx.row.path
      assert requests() == 0
    end

    test "with fallback :local_cache (default) a placeholder image says the media is being prepared, with Retry-After and a short cache, and never the origin",
         ctx do
      provider!(ctx, %{"status" => "processing"})

      conn = redir(ctx, "image/svg+xml,image/webp,*/*;q=0.8")

      assert conn.status == 202
      assert location(conn) == nil
      assert header(conn, "vary") =~ "accept"
      assert header(conn, "content-type") =~ "image/svg+xml"
      assert conn.resp_body =~ "<svg"
      assert conn.resp_body =~ ~r/prepar/i
      assert String.to_integer(header(conn, "retry-after")) > 0
      assert header(conn, "cache-control") =~ ~r/max-age=\d+/
      refute conn.resp_body =~ ctx.row.path
      assert requests() == 1

      assert redir(ctx, "image/svg+xml").status == 202
      assert requests() == 0
    end

    test "the placeholder is the WebP when Accept does not include SVG, whatever else it says",
         ctx do
      provider!(ctx, %{"status" => "processing"})

      for accept <- ["image/avif,image/webp,*/*", nil, "image/*", "*/*", "image/png"] do
        conn = redir(ctx, accept)

        assert conn.status in [302, 307]

        assert location(conn) ==
                 Bonfire.Common.URIs.static_path("/images/placeholder-preparing.webp")

        assert header(conn, "vary") =~ "accept"
        assert String.to_integer(header(conn, "retry-after")) > 0
        assert header(conn, "cache-control") =~ ~r/max-age=\d+/
      end
    end

    test "an :enqueued answer is asked again after the short cache time, an :ok one is not",
         ctx do
      origin_only(ctx)
      Process.put([:bonfire_files, :url_cache_ttl_enqueued], 50)
      provider!(ctx, %{"status" => "enqueued"})

      redir(ctx)
      assert requests() == 1
      Process.sleep(80)
      redir(ctx)
      assert requests() == 1

      provider!(ctx, %{"status" => "ok"})
      Process.sleep(80)
      redir(ctx)
      assert requests() == 1

      Process.sleep(80)
      redir(ctx)
      assert requests() == 0
    end
  end

  describe "once the provider has it" do
    test "the hold becomes :ok and the redirect is the provider's signed URL", ctx do
      provider!(ctx, %{"status" => "ok"})

      conn = redir(ctx)

      assert conn.status == 302
      assert %Hold{status: :ok} = reload_hold(ctx)
      assert {:ok, %Media{file: %Entrepot.Locator{}} = media} = Media.one(id: ctx.row.id)

      peer = ctx.peer.local_id |> Bonfire.Fasp.Peer.get(:client) |> Bonfire.Fasp.Peer.to_fasp()

      assert location(conn) ==
               Fasp.Media.PublicUrl.build(peer, "ns1", ctx.hold.request_id, "png")

      assert Bonfire.Files.remote_url(nil, media) == location(conn)
    end

    test "a hold already :ok whose row has no file yet gets its file and the provider's URL, with no request",
         ctx do
      ctx.hold |> Hold.changeset(%{status: :ok}) |> repo().update!()
      provider!(ctx, %{"status" => "rejected"})

      conn = redir(ctx)

      assert conn.status == 302
      assert location(conn) =~ "/rms/v0/p/ns1/#{ctx.hold.request_id}/"
      assert requests() == 0
    end

    test "when the namespace can't be had the origin is the answer", ctx do
      provider!(ctx, %{"status" => "ok"}, namespace: :error)

      capture_log(fn -> assert location(redir(ctx)) == ctx.row.path end)
    end
  end

  describe "once the provider refuses" do
    test "the hold is :rejected, the origin is the answer, and with :local_cache the local job is queued",
         ctx do
      provider!(ctx, %{"status" => "rejected", "reason" => %{"code" => "unreachable"}})

      conn = redir(ctx)

      assert conn.status == 302
      assert location(conn) == ctx.row.path
      assert %Hold{status: :rejected, reason_code: "unreachable"} = reload_hold(ctx)

      assert ctx.row.id in for(
               %{args: %{"media_id" => id}} <- all_enqueued(worker: RemoteMediaWorker),
               do: id
             )
    end
  end

  describe "controls" do
    test "a row with no hold answers the origin and makes no request", ctx do
      repo().delete_all(Ecto.Query.from(h in Hold, where: h.id == ^ctx.row.id))
      provider!(ctx, %{"status" => "ok"})

      conn = redir(ctx)

      assert conn.status == 302
      assert location(conn) == ctx.row.path
      assert requests() == 0
    end

    test "a row stored here answers its own storage URL and makes no request, whatever its hold says",
         ctx do
      id = "data/uploads/#{ctx.me.id}/images/#{ctx.row.id}.png"

      ctx.row
      |> Ecto.Changeset.change(
        path: id,
        file: %Entrepot.Locator{storage: Entrepot.Storages.Disk, id: id}
      )
      |> repo().update!()

      provider!(ctx, %{"status" => "ok"})

      conn = redir(ctx)

      assert conn.status == 302
      assert location(conn) =~ "/data/uploads/"
      assert requests() == 0
      assert %Hold{status: :enqueued} = reload_hold(ctx)
    end
  end
end
