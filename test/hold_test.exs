# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.HoldTest do
  @moduledoc """
  The holds multimixin: which FASP (an AP Peer) holds a copy of a `Media` file, one row per (media, Peer), found again by the FASP's own request id.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Ecto.Query, only: [from: 2]
  import Bonfire.Common.Config, only: [repo: 0]

  alias Bonfire.Files
  alias Bonfire.Files.Hold
  alias Bonfire.Files.Media

  defp media!(me, label) do
    {:ok, media} =
      Files.save_url_as_media(
        me,
        "https://hold.example.com/#{label}-#{System.unique_integer([:positive])}/a.jpg",
        %{media_type: "image/jpeg"}
      )

    media
  end

  # the AP Peer of a FASP's host
  defp ap_peer!(label) do
    {:ok, peer} =
      Bonfire.Federate.ActivityPub.Instances.get_or_create(
        "https://#{label}-#{System.unique_integer([:positive])}.hold.local"
      )

    peer.id
  end

  setup do
    me = fake_user!()
    {:ok, me: me, media: media!(me, "a"), peer: ap_peer!("fasp")}
  end

  defp insert_hold(media, peer, request_id, attrs \\ %{}) do
    %Hold{id: media.id, peer_id: peer, request_id: request_id, status: :enqueued}
    |> Map.merge(attrs)
    |> Hold.changeset(%{})
    |> repo().insert()
  end

  defp holds_of(media), do: repo().all(from(h in Hold, where: h.id == ^media.id))

  test "a hold for a real Media row and a real Peer is stored", %{media: media, peer: peer} do
    media_id = media.id

    assert {:ok, %Hold{}} = insert_hold(media, peer, "r1", %{reason_code: "private"})

    assert [%Hold{id: ^media_id, peer_id: ^peer, request_id: "r1", status: :enqueued}] =
             holds_of(media)
  end

  test "the status is stored as a number and read back as its name", %{me: me, peer: peer} do
    for {status, number} <- [enqueued: 1, ok: 2, rejected: 3] do
      other = media!(me, "s-#{status}")
      {:ok, _} = insert_hold(other, peer, "r-#{status}", %{status: status})
      {:ok, dumped_id} = Needle.UID.dump(other.id)

      assert %{rows: [[^number]]} =
               Ecto.Adapters.SQL.query!(
                 repo(),
                 "SELECT status FROM #{Hold.__schema__(:source)} WHERE id = $1",
                 [dumped_id]
               )

      assert [%Hold{status: ^status}] = holds_of(other)
    end
  end

  test "a status that is not one of the three is refused", %{media: media, peer: peer} do
    assert {:error, %Ecto.Changeset{errors: errors}} =
             %Hold{id: media.id, peer_id: peer}
             |> Hold.changeset(%{request_id: "r1", status: "stored"})
             |> repo().insert()

    assert Keyword.has_key?(errors, :status)
  end

  test "a second hold with the same media and Peer is refused, another Peer is accepted",
       %{media: media, peer: peer} do
    assert {:ok, _} = insert_hold(media, peer, "r1")

    assert {:error, %Ecto.Changeset{errors: errors}} = insert_hold(media, peer, "r2")
    assert Keyword.has_key?(errors, :peer_id)

    assert {:ok, _} = insert_hold(media, ap_peer!("other"), "r1")
    assert length(holds_of(media)) == 2
  end

  test "the same Peer and request id on another media is refused, a different request id is accepted",
       %{me: me, media: media, peer: peer} do
    other = media!(me, "other")
    assert {:ok, _} = insert_hold(media, peer, "r1")

    assert {:error, %Ecto.Changeset{errors: errors}} = insert_hold(other, peer, "r1")
    assert Keyword.has_key?(errors, :request_id)

    assert {:ok, _} = insert_hold(other, peer, "r2")

    # the control: the same request id under another Peer is a different request
    assert {:ok, _} = insert_hold(other, ap_peer!("other"), "r1")
  end

  test "deleting the Media deletes its holds, and only its holds", %{
    me: me,
    media: media,
    peer: peer
  } do
    other = media!(me, "other")
    {:ok, _} = insert_hold(media, peer, "r1")
    {:ok, _} = insert_hold(other, peer, "r2")
    assert [_] = holds_of(media)

    # a Media is a pointable: deleting its pointer deletes the Media row and, through the mixin's strong pointer, its holds
    {1, _} = repo().delete_all(from(p in Needle.Pointer, where: p.id == ^media.id))

    assert [] = repo().all(from(m in Media, where: m.id == ^media.id))
    assert [] = holds_of(media)
    assert [_] = holds_of(other)
  end

  test "deleting the Peer deletes its holds, and only its holds", %{
    me: me,
    media: media,
    peer: peer
  } do
    other_peer = ap_peer!("other")
    other = media!(me, "other")
    {:ok, _} = insert_hold(media, peer, "r1")
    {:ok, _} = insert_hold(other, peer, "r2")
    {:ok, _} = insert_hold(media, other_peer, "r3")

    {1, _} = repo().delete_all(from(p in Needle.Pointer, where: p.id == ^peer))

    assert [%Hold{peer_id: ^other_peer}] = holds_of(media)
    assert [] = holds_of(other)
  end

  test "a hold needs a status and a request id", %{media: media, peer: peer} do
    assert {:error, %Ecto.Changeset{errors: errors}} =
             Hold.changeset(%Hold{id: media.id, peer_id: peer}, %{})
             |> repo().insert()

    assert Keyword.has_key?(errors, :status)
    assert Keyword.has_key?(errors, :request_id)
  end

  test "a hold for a Media that does not exist is refused", %{peer: peer} do
    assert_raise Ecto.ConstraintError, fn ->
      %Hold{id: Needle.UID.generate(Media), peer_id: peer, request_id: "r1", status: :enqueued}
      |> repo().insert()
    end
  end

  test "a hold for a Peer that does not exist is refused", %{media: media} do
    assert {:error, %Ecto.Changeset{errors: errors}} =
             insert_hold(media, Needle.UID.generate(Bonfire.Data.ActivityPub.Peer), "r1")

    assert Keyword.has_key?(errors, :peer)
  end

  test "media.holds preloads", %{me: me, media: media, peer: peer} do
    other = media!(me, "other")
    {:ok, _} = insert_hold(media, peer, "r1")
    {:ok, _} = insert_hold(media, ap_peer!("other"), "r1")

    assert %{holds: [_, _] = holds} = repo().preload(media, :holds)
    assert Enum.all?(holds, &(&1.id == media.id))

    # the control: a media with no hold preloads an empty list
    assert %{holds: []} = repo().preload(other, :holds)
  end
end
