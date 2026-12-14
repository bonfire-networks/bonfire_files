defmodule Bonfire.Files.DataMigrations.FlagPrimaryImageLinksTest do
  @moduledoc """
  A Media that has the cover flag in its metadata (as before the flag moved to the link row) gets every link row of it flagged, whether the flag is `true` or `"true"`. A Media without the key keeps its link rows as they are. The metadata key is left in place, and a second run changes nothing.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  import Ecto.Query
  import Bonfire.Common.Config, only: [repo: 0]
  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.DataMigrations.FlagPrimaryImageLinks, as: Migration
  alias Bonfire.Files.{ImageUploader, Media}

  defp user! do
    user = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{user.id}") end)
    user
  end

  defp attached!(user, file, metadata_flag) do
    assert {:ok, media} = Files.upload(ImageUploader, user, file, %{})

    if metadata_flag != :none do
      repo().update_all(
        from(m in Media,
          where: m.id == ^media.id,
          update: [
            set: [metadata: fragment("? || ?", m.metadata, ^%{"primary_image" => metadata_flag})]
          ]
        ),
        []
      )
    end

    assert {:ok, post} =
             Bonfire.Posts.publish(
               current_user: user,
               post_attrs: %{post_content: %{html_body: "a post"}, uploaded_media: [media]},
               boundary: "public"
             )

    {media, post}
  end

  defp link_flag(media, post),
    do:
      repo().one(
        from(f in Files,
          where: f.media_id == ^media.id and f.id == ^post.id,
          select: f.primary_image
        )
      )

  defp run, do: Migration.base_query() |> repo().all() |> Migration.migrate(repo: repo())

  test "the link rows of a Media flagged with true are flagged" do
    {media, post} = attached!(user!(), image_file(), true)
    assert is_nil(link_flag(media, post))

    run()

    assert link_flag(media, post) == true
  end

  test "the link rows of a Media flagged with \"true\" are flagged" do
    {media, post} = attached!(user!(), image_file(), "true")

    run()

    assert link_flag(media, post) == true
  end

  test "a Media without the key keeps its link rows unflagged" do
    {media, post} = attached!(user!(), icon_file(), :none)

    run()

    assert is_nil(link_flag(media, post))
  end

  test "the metadata key stays, and a second run changes nothing" do
    {media, post} = attached!(user!(), image_file(), true)

    run()
    run()

    assert link_flag(media, post) == true
    assert {:ok, %Media{metadata: %{"primary_image" => true}}} = Media.one(id: media.id)
  end
end
