# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.UpdateObjectMediaTest do
  @moduledoc """
  `Bonfire.Files.update_object_media/3` makes an object's media the ones at some URLs: the function that makes the media is called only when the URLs differ from the object's media now, and may answer `:keep` to leave the object as it is.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Common.Config, only: [repo: 0]
  import Bonfire.Social.Fake, only: [post_with_media: 3]

  alias Bonfire.Files

  setup do
    me = fake_user!()
    post = post_with_media(me, :images, "update object media")
    {:ok, me: me, post: repo().preload(post, files: :media)}
  end

  defp media_ids(object), do: object.files |> Enum.map(& &1.media_id) |> Enum.sort()

  test "nothing is made when the URLs are those of the object's media", %{post: post} do
    urls = Enum.map(post.files, & &1.media.path)
    test_pid = self()

    assert {:ok, same} =
             Files.update_object_media(post, urls, fn ->
               send(test_pid, :made)
               []
             end)

    refute_received :made
    assert media_ids(same) == media_ids(post)
  end

  test "the media are replaced by what the function makes when the URLs differ", %{
    me: me,
    post: post
  } do
    other = Bonfire.Social.Fake.upload_media(:images, me, "another image")

    assert {:ok, updated} =
             Files.update_object_media(post, ["https://example.com/another.png"], fn ->
               [other]
             end)

    assert media_ids(updated) == [other.id]
  end

  test "the object keeps its media, and nothing is written, when the function answers :keep", %{
    post: post
  } do
    before_ids = media_ids(post)

    assert {:ok, kept} =
             Files.update_object_media(post, ["https://example.com/another.png"], fn -> :keep end)

    assert media_ids(kept) == before_ids
    assert media_ids(repo().preload(post, [files: :media], force: true)) == before_ids
  end
end
