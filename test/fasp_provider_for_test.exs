# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspProviderForTest do
  @moduledoc """
  `Bonfire.Files.Fasp.provider_for/1`: which FASP stores a media of a content type: the first, in the admin's order, of those with `rms` enabled whose `features` list the type. One whose `features` can't be read counts as accepting any type.

  What the FASPs answer to `features` is stubbed (the call itself is tested in fasp_ex_media).
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  require Repatch

  alias Bonfire.Common.Settings
  alias Bonfire.Files.Fasp, as: FilesFasp

  @rms %{"id" => "rms", "version" => "0.1"}

  setup do
    Bonfire.Common.Cache.remove_group(:lists)
    :ok
  end

  defp fasp!(content_types, inserted_at) do
    {:ok, peer} =
      Bonfire.Fasp.Adapter.insert_peer(%Fasp.Peer{
        role: :client,
        base_url: "https://fasp.example.com/fasp",
        local_id: Fasp.Keys.generate_id(),
        remote_id: "our-id-at-the-fasp",
        private_key: Fasp.Keys.generate(),
        remote_public_key: {:ed_pub, :ed25519, elem(Fasp.Keys.generate(), 2)},
        capabilities: [@rms],
        state: :registered
      })

    Bonfire.Fasp.repo().get_by!(Bonfire.Fasp.Peer, local_id: peer.local_id)
    |> Ecto.Changeset.change(inserted_at: inserted_at)
    |> Bonfire.Fasp.repo().update!()

    Process.put({:content_types, peer.local_id}, content_types)
    peer
  end

  # what each peer answers to `features`: its content types, `:error` for a failed call, `nil` for none listed
  setup do
    test = self()

    Repatch.patch(Fasp.Media.Client, :features, [mode: :local], fn peer ->
      send(test, {:features, peer.local_id})

      case Process.get({:content_types, peer.local_id}) do
        :error ->
          {:error, :unavailable}

        nil ->
          {:ok, %{content_security_policy_hosts: [], content_types: [], representations: []}}

        types ->
          {:ok, %{content_security_policy_hosts: [], content_types: types, representations: []}}
      end
    end)

    :ok
  end

  defp order!(peers) do
    Settings.put_raw([:bonfire_fasp, :peer_order], Enum.map(peers, & &1.local_id),
      scope: :instance,
      skip_boundary_check: true
    )
  end

  defp provider_for(type), do: with(%{local_id: id} <- FilesFasp.provider_for(type), do: id)

  @old ~U[2026-01-01 00:00:00.000000Z]
  @new ~U[2026-02-01 00:00:00.000000Z]

  test "no provider gives nil" do
    assert nil == FilesFasp.provider_for("image/png")
  end

  test "one provider listing image/png is picked for a PNG and not for an MP4" do
    peer = fasp!(["image/png"], @old)
    assert peer.local_id == provider_for("image/png")
    assert nil == provider_for("video/mp4")
  end

  test "of two, the one that lists the type: the newer for a PNG, the older for an MP4" do
    older = fasp!(["video/mp4"], @old)
    newer = fasp!(["image/png"], @new)
    assert newer.local_id == provider_for("image/png")
    assert older.local_id == provider_for("video/mp4")
  end

  test "the admin's order decides between two that list the type, and a listed one that does not is skipped" do
    older = fasp!(["image/png"], @old)
    newer = fasp!(["image/png", "video/mp4"], @new)
    assert newer.local_id == provider_for("image/png")

    {:ok, _} = order!([older, newer])
    assert older.local_id == provider_for("image/png")
    # the older is first but leaves out MP4, so it is skipped
    assert newer.local_id == provider_for("video/mp4")

    {:ok, _} = order!([newer, older])
    assert newer.local_id == provider_for("image/png")
  end

  test "a provider whose features call fails is picked for any type, in its place in the order" do
    unreadable = fasp!(:error, @old)
    listing = fasp!(["image/png"], @new)

    # the listing one is newer, so first
    assert listing.local_id == provider_for("image/png")
    assert unreadable.local_id == provider_for("video/mp4")

    {:ok, _} = order!([unreadable, listing])
    assert unreadable.local_id == provider_for("image/png")
  end

  test "a provider that lists no content types is picked for any type" do
    peer = fasp!(nil, @old)
    assert peer.local_id == provider_for("image/png")
    assert peer.local_id == provider_for("video/mp4")
  end

  test "features are asked once per provider, and again after the provider changes" do
    peer = fasp!(["image/png"], @old)
    assert peer.local_id == provider_for("image/png")
    assert peer.local_id == provider_for("image/png")
    assert_received {:features, id} when id == peer.local_id
    refute_received {:features, _}

    {:ok, _} = Bonfire.Fasp.Adapter.update_peer(peer, %{capabilities: [@rms]})
    assert peer.local_id == provider_for("image/png")
    assert_received {:features, _}
  end
end
