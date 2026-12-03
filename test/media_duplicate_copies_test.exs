# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.MediaDuplicateCopiesTest do
  @moduledoc """
  `Media.Queries.duplicate_remote_copies/0` selects each copy of a remote media but the earliest of its AP id (`metadata.json_ld.id`), and `Media.Queries.earliest_id_by_ap_id/1` the earliest one: what the data migration that removes the copies keeps.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Files.Media
  alias Bonfire.Files.Media.Queries

  @ap_id "https://tube.example.com/videos/watch/59353f51"
  @other_ap_id "https://tube.example.com/videos/watch/0ebcbb97"

  defp copy_of(creator, ap_id, n) do
    # ULIDs of the same millisecond are not ordered
    Process.sleep(2)

    {:ok, media} =
      Media.insert(
        creator,
        "#{ap_id}/files/#{n}.mp4",
        %{id: Needle.UID.generate(Media), size: 0},
        %{
          media_type: "video/mp4",
          metadata: %{json_ld: %{"id" => ap_id, "type" => "Video", "views" => n}}
        }
      )

    media.id
  end

  test "selects each copy but the earliest of its AP id, and finds the earliest" do
    creator = Bonfire.Me.Fake.fake_user!()
    [first, second, third] = for n <- 1..3, do: copy_of(creator, @ap_id, n)
    only = copy_of(creator, @other_ap_id, 1)

    copies = Bonfire.Common.Repo.all(Queries.duplicate_remote_copies())
    selected = Enum.map(copies, & &1.id)

    assert Enum.sort([second, third]) == Enum.sort(selected)
    refute first in selected
    refute only in selected
    assert Enum.all?(copies, &(&1.ap_id == @ap_id))

    assert [^first] = Bonfire.Common.Repo.all(Queries.earliest_id_by_ap_id(@ap_id))
    assert [^only] = Bonfire.Common.Repo.all(Queries.earliest_id_by_ap_id(@other_ap_id))
  end
end
