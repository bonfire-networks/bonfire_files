# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspHookTest do
  @moduledoc """
  `Bonfire.Files.Fasp.receive_hook/2`: a provider's webhook (`create`, `reject`, `delete`) applied to the hold it names, for the verified peer only.

  The provider is mocked as in `Bonfire.Files.FaspCheckHoldTest` (`Bonfire.Files.TestFaspProvider`); no call is made to it by a hook.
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

  defp held!(ctx), do: Provider.held!(ctx, ctx.me)

  defp reload(%Hold{id: id, peer_id: peer_id}),
    do: repo().get_by(Hold, id: id, peer_id: peer_id)

  defp set_status!(hold, status),
    do: hold |> Hold.changeset(%{status: status}) |> repo().update!()

  defp local_job_ids,
    do: for(%{args: %{"media_id" => id}} <- all_enqueued(worker: RemoteMediaWorker), do: id)

  defp body(hook, hold, extra) do
    data =
      Map.merge(
        %{
          "id" => hold.request_id,
          "activitypubId" => "https://mocked.local/pub/1234",
          "originalUrl" => "https://mocked.local/media/a.png"
        },
        extra
      )

    Jason.encode!(%{"hook" => hook, "data" => data})
  end

  defp create_body(hold),
    do:
      body("create", hold, %{
        "status" => "ok",
        "contentType" => "image/png",
        "extension" => ".png"
      })

  defp reject_body(hold, code \\ "private"),
    do:
      body("reject", hold, %{
        "status" => "rejected",
        "reason" => %{"code" => code, "message" => "m"}
      })

  test "a create hook makes an :enqueued hold :ok and gives its media the locator file", ctx do
    {row, hold} = held!(ctx)

    assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, create_body(hold))

    assert %Hold{status: :ok} = reload(hold)

    assert {:ok, %Media{file: %Entrepot.Locator{id: id, storage: storage}}} =
             Media.one(id: row.id)

    assert id == "#{hold.peer_id}/#{hold.request_id}"
    assert to_string(storage) =~ "Bonfire.Files.FaspStorage"
    # the hook carries the answer: the provider is not asked
    refute_received {:media_request, _}
  end

  test "a reject hook makes an :enqueued hold :rejected with the reason's code, and runs the fallback once",
       ctx do
    {row, hold} = held!(ctx)
    assert local_job_ids() == []

    assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, reject_body(hold))

    assert %Hold{status: :rejected, reason_code: "private"} = reload(hold)
    assert local_job_ids() == [row.id]

    assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, reject_body(hold))
    assert local_job_ids() == [row.id]
  end

  test "a hook whose request id the provider sends as an integer finds the hold by its string",
       ctx do
    {_row, hold} = held!(ctx)
    hold = hold |> Hold.changeset(%{request_id: "4242"}) |> repo().update!()

    json =
      Jason.encode!(%{
        "hook" => "create",
        "data" => %{
          "id" => 4242,
          "activitypubId" => "https://mocked.local/pub/1234",
          "status" => "ok"
        }
      })

    capture_log(fn -> assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, json) end)

    assert %Hold{status: :ok} = reload(hold)
  end

  for hook <- ["create", "reject"] do
    test "a #{hook} hook on an :ok hold changes nothing", ctx do
      {row, hold} = held!(ctx)
      hold = set_status!(hold, :ok)

      body =
        if unquote(hook) == "create", do: create_body(hold), else: reject_body(hold)

      assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, body)

      assert %Hold{status: :ok, reason_code: nil} = reload(hold)
      assert local_job_ids() == []
      assert {:ok, %Media{file: nil}} = Media.one(id: row.id)
    end
  end

  test "a hook on a :rejected hold changes nothing", ctx do
    {_row, hold} = held!(ctx)
    hold = hold |> Hold.changeset(%{status: :rejected, reason_code: "x"}) |> repo().update!()

    assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, create_body(hold))

    assert %Hold{status: :rejected, reason_code: "x"} = reload(hold)
  end

  test "an unknown request id returns :ok and writes nothing", ctx do
    {_row, hold} = held!(ctx)

    assert :ok =
             Bonfire.Files.Fasp.receive_hook(
               ctx.peer,
               create_body(%{hold | request_id: "no-such-request"})
             )

    assert %Hold{status: :enqueued} = reload(hold)
  end

  test "another peer's hook leaves the hold as it is", ctx do
    {_row, hold} = held!(ctx)
    other = Provider.register!("https://fasp2.example.com/fasp")
    refute other.peer.local_id == ctx.peer.local_id

    assert :ok = Bonfire.Files.Fasp.receive_hook(other.peer, create_body(hold))
    assert :ok = Bonfire.Files.Fasp.receive_hook(other.peer, reject_body(hold))

    assert %Hold{status: :enqueued, reason_code: nil} = reload(hold)
    assert local_job_ids() == []
  end

  test "a delete hook is not acted on and is logged", ctx do
    {_row, hold} = held!(ctx)

    json =
      body("delete", hold, %{
        "status" => "deleted",
        "reason" => %{"code" => "deleted", "message" => "Deleted from origin"}
      })

    log = capture_log(fn -> assert :ok = Bonfire.Files.Fasp.receive_hook(ctx.peer, json) end)

    assert log =~ "delete"
    assert %Hold{status: :enqueued} = reload(hold)
  end

  test "an unknown hook returns :ok and is logged", ctx do
    {_row, hold} = held!(ctx)

    log =
      capture_log(fn ->
        assert :ok =
                 Bonfire.Files.Fasp.receive_hook(
                   ctx.peer,
                   body("archive", hold, %{"status" => "ok"})
                 )
      end)

    assert log =~ "archive"
    assert %Hold{status: :enqueued} = reload(hold)
  end

  test "a body that is not JSON, or has no hook or no data, is an error", ctx do
    assert {:error, :invalid} = Bonfire.Files.Fasp.receive_hook(ctx.peer, "not json")
    assert {:error, :invalid} = Bonfire.Files.Fasp.receive_hook(ctx.peer, nil)

    assert {:error, :invalid} =
             Bonfire.Files.Fasp.receive_hook(ctx.peer, ~s({"data": {"id": "1"}}))

    assert {:error, :invalid} = Bonfire.Files.Fasp.receive_hook(ctx.peer, ~s({"hook": "create"}))

    assert {:error, :invalid} =
             Bonfire.Files.Fasp.receive_hook(ctx.peer, ~s({"hook": "create", "data": {}}))
  end
end
