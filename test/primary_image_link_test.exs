# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.PrimaryImageLinkTest do
  @moduledoc """
  The cover flag of an object's image is kept on the link of the object to the media (the `bonfire_files` row), not on the media: an upload of bytes the creator uploaded before gets their earlier row back, and the flag of the new upload still reaches the post. The same image can be the cover of one post and a plain image of another. `Bonfire.Files.media_preloader/0` reads the flag back with the media, in one query.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Common.Config, only: [repo: 0]
  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.{ImageUploader, Media}

  setup do
    user = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{user.id}") end)
    {:ok, me: user}
  end

  defp upload!(me, file, attrs \\ %{}) do
    assert {:ok, media} = Files.upload(ImageUploader, me, file, attrs)
    media
  end

  defp publish!(me, media, text) do
    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: me,
               post_attrs: %{post_content: %{html_body: text}, uploaded_media: [media]},
               boundary: "public"
             )

    post
  end

  defp read_media(post),
    do: repo().preload(post, [media: Files.media_preloader()], force: true).media

  describe "an image uploaded again, as the cover" do
    test "is the cover of the post it is attached to, though the upload gave the earlier row back",
         %{me: me} do
      first = upload!(me, image_file())
      second = upload!(me, image_file(), %{metadata: %{"primary_image" => true}})

      assert second.id == first.id
      assert second.primary_image == true

      post = publish!(me, second, "a post with a cover")

      assert {%Media{id: cover_id}, []} = Files.split_primary_image(read_media(post))
      assert cover_id == first.id
    end

    test "control: two different files, the flagged one is the cover and the other is not", %{
      me: me
    } do
      plain = upload!(me, icon_file())
      cover = upload!(me, image_file(), %{metadata: %{"primary_image" => true}})
      refute plain.id == cover.id

      assert {:ok, post} =
               Bonfire.Posts.publish(
                 current_user: me,
                 post_attrs: %{
                   post_content: %{html_body: "two images"},
                   uploaded_media: [plain, cover]
                 },
                 boundary: "public"
               )

      assert {%Media{id: cover_id}, [%Media{id: other_id}]} =
               Files.split_primary_image(read_media(post))

      assert cover_id == cover.id
      assert other_id == plain.id
    end
  end

  describe "one image in two posts" do
    test "is the cover of the post that flagged it, and a plain image of the other", %{me: me} do
      as_cover = upload!(me, image_file(), %{metadata: %{"primary_image" => true}})
      plain_again = upload!(me, image_file())
      assert plain_again.id == as_cover.id

      first = publish!(me, as_cover, "image as the cover")
      second = publish!(me, plain_again, "same image, no cover")

      assert {%Media{id: id}, []} = Files.split_primary_image(read_media(first))
      assert id == as_cover.id

      assert {nil, [%Media{id: id}]} = Files.split_primary_image(read_media(second))
      assert id == as_cover.id
    end

    test "a plain `:media` preload leaves the flag unset", %{me: me} do
      cover = upload!(me, image_file(), %{metadata: %{"primary_image" => true}})
      post = publish!(me, cover, "plain preload")

      assert [%Media{primary_image: nil}] = repo().preload(post, [:media], force: true).media
    end
  end
end
