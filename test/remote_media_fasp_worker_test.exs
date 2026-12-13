# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteMediaFaspWorkerTest do
  @moduledoc """
  The job that asks a media provider to store the files of one post: the request it sends, the holds it records, and what it does when the provider can't be reached (the fallback knob). Its args are those of the job `RemoteMedia.queue/2` enqueues.

  The provider is mocked with signed answers (`Tesla.Mock`).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  use Oban.Testing, repo: Bonfire.Common.Repo

  import Ecto.Query, only: [from: 2]
  import Bonfire.Common.Config, only: [repo: 0]
  import ExUnit.CaptureLog

  alias Bonfire.Common.Config
  alias Bonfire.Files

  alias Bonfire.Files.{
    Hold,
    ImageUploader,
    Media,
    RemoteMedia,
    RemoteMediaPresets,
    RemoteMediaWorker
  }

  @base "https://fasp.example.com/fasp"
  @ap_id "https://mocked.local/pub/1234"

  setup do
    Config.put([RemoteMediaPresets, :preset], :default)
    Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})
    Bonfire.Common.Cache.remove_group(:lists)

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    me = fake_user!()
    key = Fasp.Keys.generate()

    {:ok, peer} =
      Bonfire.Fasp.Adapter.insert_peer(
        struct(Fasp.Peer, %{
          role: :client,
          base_url: @base,
          local_id: Fasp.Keys.generate_id(),
          remote_id: "our-id-at-the-fasp",
          private_key: Fasp.Keys.generate(),
          remote_public_key: {:ed_pub, :ed25519, elem(key, 2)},
          capabilities: [%{"id" => "rms", "version" => "0.1"}],
          state: :registered
        })
      )

    Process.put(:ssrf_allow_hosts, ["fasp.example.com:443"])
    {:ok, me: me, peer: peer, key: key}
  end

  defp signed(status, body, key, peer) do
    body = Jason.encode!(body)
    digest = HTTPSignatures.ContentDigest.build(body)
    {sig_input, sig} = Fasp.Signature.sign_response(key, peer.remote_id, status, digest)

    %Tesla.Env{
      status: status,
      body: body,
      headers: [
        {"content-type", "application/json"},
        {"content-digest", digest},
        {"signature-input", sig_input},
        {"signature", sig}
      ]
    }
  end

  # the provider takes PNGs, and answers a batch with `batch.(urls)` (the media list) and `status`, signed unless `signed: false`
  defp provider!(ctx, batch \\ nil, opts \\ []) do
    %{key: key, peer: peer} = ctx
    test = self()
    status = opts[:status] || 202

    Tesla.Mock.mock(fn
      %{method: :get, url: @base <> "/rms/v0/features"} ->
        signed(200, %{"contentTypes" => ["image/png"]}, key, peer)

      %{method: :post, url: @base <> "/rms/v0/media/batch", body: sent} ->
        send(test, {:batch, Jason.decode!(sent)})
        urls = Jason.decode!(sent)["urls"]

        media =
          if batch,
            do: batch.(urls),
            else:
              urls
              |> Enum.with_index(1)
              |> Enum.map(fn {u, i} -> %{"url" => u, "id" => "prov-#{i}"} end)

        if opts[:unsigned],
          do: %Tesla.Env{
            status: status,
            body: Jason.encode!(%{"media" => media}),
            headers: [{"content-type", "application/json"}]
          },
          else: signed(status, %{"media" => media}, key, peer)
    end)
  end

  defp hotlink(me, name) do
    assert {:ok, row} =
             Files.save_url_as_media(
               me,
               "https://mocked.local/media/#{name}-#{System.unique_integer([:positive])}.png",
               %{media_type: "image/png", client_name: name, metadata: %{"alt" => "x"}},
               ImageUploader
             )

    row
  end

  # what ingest does for a public post: the store job it enqueues, whose args the worker is given
  defp store_job!(rows) do
    RemoteMedia.queue(rows, scope: :public, ap_id: @ap_id)

    assert [job] =
             all_enqueued(worker: RemoteMediaWorker) |> Enum.filter(&is_binary(&1.args["ap_id"]))

    job
  end

  defp holds_of(rows) do
    ids = Enum.map(rows, & &1.id)
    repo().all(from(h in Hold, where: h.id in ^ids, order_by: h.id))
  end

  defp local_job_ids,
    do: for(%{args: %{"media_id" => id}} <- all_enqueued(worker: RemoteMediaWorker), do: id)

  defp stays_a_hotlink?(rows),
    do: Enum.all?(rows, fn row -> match?({:ok, %Media{file: nil}}, Media.one(id: row.id)) end)

  test "the job sends the post's AP id and the urls, and records one enqueued hold per url",
       ctx do
    provider!(ctx)
    rows = [hotlink(ctx.me, "a"), hotlink(ctx.me, "b")]
    job = store_job!(rows)

    assert :ok = perform_job(RemoteMediaWorker, job.args)

    assert_received {:batch, sent}
    assert sent["activitypubId"] == @ap_id
    assert Enum.sort(sent["urls"]) == Enum.sort(Enum.map(rows, & &1.path))

    assert holds = holds_of(rows)
    assert length(holds) == 2

    for hold <- holds do
      assert hold.peer_id == ctx.peer.local_id
      assert hold.status == :enqueued
      assert String.starts_with?(hold.request_id, "prov-")
    end

    # no poll job, no local job, and the rows are still links to their origin
    assert [_only_the_store_job] = all_enqueued(worker: RemoteMediaWorker)
    assert local_job_ids() == []
    assert stays_a_hotlink?(rows)
  end

  test "a provider id sent as a JSON integer is stored as a string", ctx do
    provider!(ctx, fn [url] -> [%{"url" => url, "id" => 4711}] end)
    [row] = rows = [hotlink(ctx.me, "a")]

    capture_log(fn -> assert :ok = perform_job(RemoteMediaWorker, store_job!(rows).args) end)

    assert [%Hold{request_id: "4711"}] = holds_of([row])
  end

  test "an answered url that matches no row is ignored, with a warning", ctx do
    provider!(ctx, fn [url] ->
      [%{"url" => url, "id" => "p1"}, %{"url" => "https://mocked.local/other.png", "id" => "p2"}]
    end)

    rows = [hotlink(ctx.me, "a")]

    log =
      capture_log(fn -> assert :ok = perform_job(RemoteMediaWorker, store_job!(rows).args) end)

    assert log =~ "https://mocked.local/other.png"
    assert [%Hold{request_id: "p1"}] = holds_of(rows)
    assert repo().aggregate(Hold, :count) == 1
  end

  test "a row that already has a hold with this provider is not sent again", ctx do
    provider!(ctx)
    [held, other] = rows = [hotlink(ctx.me, "a"), hotlink(ctx.me, "b")]
    job = store_job!(rows)

    assert {:ok, _} =
             repo().insert(
               Hold.changeset(%{
                 id: held.id,
                 peer_id: ctx.peer.local_id,
                 request_id: "old",
                 status: :ok
               })
             )

    assert :ok = perform_job(RemoteMediaWorker, job.args)

    assert_received {:batch, %{"urls" => [url]}}
    assert url == other.path
    assert [%Hold{request_id: "old", status: :ok}] = holds_of([held])
    assert [%Hold{status: :enqueued}] = holds_of([other])
  end

  test "when every row is held already, the provider is not called", ctx do
    provider!(ctx)
    [row] = rows = [hotlink(ctx.me, "a")]
    job = store_job!(rows)

    assert {:ok, _} =
             repo().insert(
               Hold.changeset(%{
                 id: row.id,
                 peer_id: ctx.peer.local_id,
                 request_id: "old",
                 status: :enqueued
               })
             )

    assert :ok = perform_job(RemoteMediaWorker, job.args)
    refute_received {:batch, _}
  end

  describe "when the provider can't store" do
    defp fail_with(ctx, :status), do: provider!(ctx, nil, status: 500)
    defp fail_with(ctx, :unsigned), do: provider!(ctx, nil, unsigned: true)

    defp fail_with(ctx, :gone) do
      provider!(ctx)

      Bonfire.Fasp.repo().delete_all(
        from(p in Bonfire.Fasp.Client.PeerProvider, where: p.id == ^ctx.peer.local_id)
      )

      Bonfire.Fasp.Client.forget_cached(ctx.peer.local_id)
    end

    for how <- [:status, :unsigned, :gone] do
      test "(#{how}) the job is cancelled, no hold is recorded, and the default fallback stores the rows here",
           ctx do
        # the job is made while the provider is up, as ingest does
        provider!(ctx)
        rows = [hotlink(ctx.me, "a"), hotlink(ctx.me, "b")]
        job = store_job!(rows)
        fail_with(ctx, unquote(how))

        capture_log(fn ->
          assert {:cancel, _} = perform_job(RemoteMediaWorker, job.args)
        end)

        assert holds_of(rows) == []
        assert Enum.sort(local_job_ids()) == Enum.sort(Enum.map(rows, & &1.id))
        assert stays_a_hotlink?(rows)
      end

      test "(#{how}) with the fallback :origin no local job is queued", ctx do
        provider!(ctx)
        rows = [hotlink(ctx.me, "a")]
        job = store_job!(rows)

        Config.put([RemoteMediaPresets, :values], %{
          public_image: :fasp_cache,
          fallback_image: :origin
        })

        fail_with(ctx, unquote(how))

        capture_log(fn ->
          assert {:cancel, _} = perform_job(RemoteMediaWorker, job.args)
        end)

        assert holds_of(rows) == []
        assert local_job_ids() == []
        assert stays_a_hotlink?(rows)
      end
    end
  end
end
