# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspCheckHoldTest do
  @moduledoc """
  `Bonfire.Files.Fasp.check_hold/1`: the on-demand check of a hold's status at the provider (`media/2`), and what a rejection does (the fallback knob).

  The provider is mocked with signed answers (`Tesla.Mock`, see `Bonfire.Files.TestFaspProvider`), as in the worker test.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  @moduletag :fasp

  use Oban.Testing, repo: Bonfire.Common.Repo

  import Bonfire.Common.Config, only: [repo: 0]
  import ExUnit.CaptureLog

  alias Bonfire.Common.Config
  alias Bonfire.Files.{Hold, Media, RemoteMediaPresets, RemoteMediaWorker}
  alias Bonfire.Files.TestFaspProvider, as: Provider

  setup do
    Config.put([RemoteMediaPresets, :preset], :default)
    Config.put([RemoteMediaPresets, :values], %{public_image: :fasp_cache})
    Bonfire.Common.Cache.remove_group(:lists)

    on_exit(fn ->
      Config.put([RemoteMediaPresets, :values], %{})
      Bonfire.Common.Cache.remove_group(:lists)
    end)

    {:ok, Map.put(Provider.register!(), :me, fake_user!())}
  end

  defp provider!(ctx, answer \\ %{"status" => "enqueued"}),
    do: Provider.mock!(ctx, media: answer)

  defp held!(ctx), do: Provider.held!(ctx, ctx.me)

  defp reload(%Hold{id: id, peer_id: peer_id}),
    do: repo().get_by(Hold, id: id, peer_id: peer_id)

  defp local_job_ids,
    do: for(%{args: %{"media_id" => id}} <- all_enqueued(worker: RemoteMediaWorker), do: id)

  defp set_status!(hold, status),
    do: hold |> Hold.changeset(%{status: status}) |> repo().update!()

  test "an answer `ok` makes the hold :ok, with one request to the provider", ctx do
    {_row, hold} = held!(ctx)
    provider!(ctx, %{"status" => "ok", "contentType" => "image/png", "extension" => "png"})

    assert {:ok, %Hold{status: :ok}} = Bonfire.Files.Fasp.check_hold(hold)

    assert %Hold{status: :ok} = reload(hold)
    assert_received {:media_request, id}
    assert id == hold.request_id
    refute_received {:media_request, _}
  end

  test "an answer `rejected` makes the hold :rejected, with the reason's code", ctx do
    {_row, hold} = held!(ctx)

    provider!(ctx, %{
      "status" => "rejected",
      "reason" => %{"code" => "unreachable", "message" => "m"}
    })

    assert {:ok, %Hold{status: :rejected, reason_code: "unreachable"}} =
             Bonfire.Files.Fasp.check_hold(hold)

    assert %Hold{status: :rejected, reason_code: "unreachable"} = reload(hold)
  end

  for status <- ["enqueued", "processing"] do
    test "an answer `#{status}` keeps the hold :enqueued", ctx do
      {_row, hold} = held!(ctx)
      provider!(ctx, %{"status" => unquote(status)})

      assert {:ok, %Hold{status: :enqueued}} = Bonfire.Files.Fasp.check_hold(hold)
      assert %Hold{status: :enqueued} = reload(hold)
    end
  end

  test "an unknown status keeps the hold :enqueued and logs a warning", ctx do
    {_row, hold} = held!(ctx)
    provider!(ctx, %{"status" => "frobnicating"})

    log =
      capture_log(fn ->
        assert {:ok, %Hold{status: :enqueued}} = Bonfire.Files.Fasp.check_hold(hold)
      end)

    assert log =~ "frobnicating"
    assert %Hold{status: :enqueued} = reload(hold)
  end

  for final <- [:ok, :rejected] do
    test "a hold that is already #{final} makes no request", ctx do
      {_row, hold} = held!(ctx)
      hold = set_status!(hold, unquote(final))
      provider!(ctx, %{"status" => "rejected", "reason" => %{"code" => "x"}})

      assert {:ok, %Hold{status: unquote(final)}} = Bonfire.Files.Fasp.check_hold(hold)
      refute_received {:media_request, _}
    end
  end

  for {name, answer} <- [status_500: {:status, 500}, unsigned: :unsigned] do
    test "a failed call (#{name}) returns the hold unchanged, nothing written", ctx do
      {_row, hold} = held!(ctx)
      provider!(ctx, unquote(Macro.escape(answer)))

      capture_log(fn ->
        assert {:ok, %Hold{status: :enqueued}} = Bonfire.Files.Fasp.check_hold(hold)
      end)

      assert %Hold{status: :enqueued, reason_code: nil} = reload(hold)
    end
  end

  test "a deleted peer returns the hold unchanged", ctx do
    {_row, hold} = held!(ctx)
    provider!(ctx, %{"status" => "ok"})

    Bonfire.Fasp.repo().delete_all(
      Ecto.Query.from(p in Bonfire.Fasp.Client.PeerProvider, where: p.id == ^ctx.peer.local_id)
    )

    Bonfire.Fasp.Client.forget_cached(ctx.peer.local_id)

    capture_log(fn ->
      assert {:ok, %Hold{status: :enqueued}} = Bonfire.Files.Fasp.check_hold(hold)
    end)

    refute_received {:media_request, _}
  end

  describe "the row's file" do
    test "an :ok hold gives its row a locator for the provider's storage, so it has a file and a URL",
         ctx do
      {row, hold} = held!(ctx)
      assert Bonfire.Files.RemoteMedia.needs_file?(row)
      provider!(ctx, %{"status" => "ok"})

      assert {:ok, %Hold{status: :ok}} = Bonfire.Files.Fasp.check_hold(hold)

      assert {:ok, %Media{file: %Entrepot.Locator{id: id, storage: storage}} = media} =
               Media.one(id: row.id)

      assert id == "#{hold.peer_id}/#{hold.request_id}"
      assert to_string(storage) =~ "Bonfire.Files.FaspStorage"
      refute Bonfire.Files.RemoteMedia.needs_file?(media)
      refute Bonfire.Files.RemoteMedia.pending?(media)
      assert Bonfire.Files.remote_url(nil, media) =~ "/rms/v0/p/ns1/#{hold.request_id}/"
    end

    for {name, answer} <- [
          rejected: %{"status" => "rejected", "reason" => %{"code" => "unreachable"}},
          enqueued: %{"status" => "enqueued"}
        ] do
      test "an answer `#{name}` leaves the row's file nil", ctx do
        {row, hold} = held!(ctx)
        provider!(ctx, unquote(Macro.escape(answer)))

        capture_log(fn -> Bonfire.Files.Fasp.check_hold(hold) end)

        assert {:ok, %Media{file: nil}} = Media.one(id: row.id)
      end
    end
  end

  describe "a rejection applies the fallback knob once" do
    defp rejecting(ctx),
      do: provider!(ctx, %{"status" => "rejected", "reason" => %{"code" => "unreachable"}})

    test "with :local_cache (default) one local job is queued for the row, and a second check queues none",
         ctx do
      {row, hold} = held!(ctx)
      rejecting(ctx)
      assert local_job_ids() == []

      assert {:ok, %Hold{status: :rejected} = rejected} = Bonfire.Files.Fasp.check_hold(hold)
      assert local_job_ids() == [row.id]

      assert {:ok, %Hold{status: :rejected}} = Bonfire.Files.Fasp.check_hold(rejected)
      assert local_job_ids() == [row.id]
    end

    test "with :origin no job is queued and the row stays a hotlink", ctx do
      {row, hold} = held!(ctx)

      Config.put([RemoteMediaPresets, :values], %{
        public_image: :fasp_cache,
        fallback_image: :origin
      })

      rejecting(ctx)

      assert {:ok, %Hold{status: :rejected}} = Bonfire.Files.Fasp.check_hold(hold)
      assert local_job_ids() == []
      assert {:ok, %Media{file: nil}} = Media.one(id: row.id)
    end

    test "an :ok answer queues no local job", ctx do
      {_row, hold} = held!(ctx)
      provider!(ctx, %{"status" => "ok"})

      assert {:ok, %Hold{status: :ok}} = Bonfire.Files.Fasp.check_hold(hold)
      assert local_job_ids() == []
    end

    test "a failed call queues no local job", ctx do
      {_row, hold} = held!(ctx)
      provider!(ctx, {:status, 500})

      capture_log(fn -> Bonfire.Files.Fasp.check_hold(hold) end)
      assert local_job_ids() == []
    end
  end
end
