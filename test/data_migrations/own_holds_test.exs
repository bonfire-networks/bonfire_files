# TODO: disabled. This instance's own copy of a media is read from `media.file`, so there are no own-hold rows and no backfill to test. The data migration was removed.
# defmodule Bonfire.Files.DataMigrations.OwnHoldsTest do
#   @moduledoc """
#   A remote media this instance already downloaded (a stored file, and the URL it came from in `metadata["urls"]`) gets one hold with no peer and no provider id: this instance's own copy. A local upload and a link to the origin (no stored file) get none.
#   """
#   use Bonfire.DataCase, async: false
#   @moduletag :backend
#   import Ecto.Query
#   import Bonfire.Common.Config, only: [repo: 0]
#   import Bonfire.Files.Simulation
#
#   alias Bonfire.Files
#   alias Bonfire.Files.DataMigrations.OwnHolds, as: Migration
#   alias Bonfire.Files.{Hold, ImageUploader, Media}
#   alias EctoSparkles.DataMigration.Runner
#
#   defp user! do
#     user = fake_user!()
#     on_exit(fn -> File.rm_rf!("data/uploads/#{user.id}") end)
#     user
#   end
#
#   # a stored file, as `Files.cache_remote/2` leaves a row: the file, and its origin URL in `metadata["urls"]`
#   defp cached_remote!(user) do
#     assert {:ok, media} = Files.upload(ImageUploader, user, image_file(), %{})
#     url = "https://origin.example.com/#{System.unique_integer([:positive])}/a.png"
#
#     repo().update_all(
#       from(m in Media,
#         where: m.id == ^media.id,
#         update: [
#           set: [
#             metadata:
#               fragment(
#                 "jsonb_set(coalesce(?, '{}'::jsonb), '{urls}', to_jsonb(?::text[]))",
#                 m.metadata,
#                 ^[url]
#               )
#           ]
#         ]
#       ),
#       []
#     )
#
#     media
#   end
#
#   defp hotlink!(user) do
#     url = "https://origin.example.com/#{System.unique_integer([:positive])}/b.png"
#     assert {:ok, media} = Files.save_url_as_media(user, url, %{media_type: "image/png"})
#     assert is_nil(media.file)
#     media
#   end
#
#   defp holds_of(media), do: repo().all(from(h in Hold, where: h.media_id == ^media.id))
#   defp run, do: Migration.base_query() |> repo().all() |> Migration.migrate(repo: repo())
#
#   test "a cached remote row gets one hold with no peer and no provider id" do
#     media = cached_remote!(user!())
#     assert [] = holds_of(media)
#
#     run()
#
#     assert [%Hold{peer_local_id: nil, remote_id: nil, status: :ok}] = holds_of(media)
#   end
#
#   test "a local upload and a link to the origin get none" do
#     user = user!()
#     assert {:ok, local} = Files.upload(ImageUploader, user, image_file(), %{})
#     hotlink = hotlink!(user)
#
#     run()
#
#     assert [] = holds_of(local)
#     assert [] = holds_of(hotlink)
#   end
#
#   test "run twice: the second run selects nothing and adds none" do
#     media = cached_remote!(user!())
#
#     run()
#     assert [_] = holds_of(media)
#
#     assert [] = Migration.base_query() |> repo().all()
#     run()
#     assert [_] = holds_of(media)
#   end
#
#   test "a row that already has a hold from a peer still gets its own" do
#     media = cached_remote!(user!())
#     repo().insert!(%Hold{media_id: media.id, status: :enqueued, peer_local_id: "p", remote_id: "r"})
#
#     run()
#
#     assert [_, _] = holds_of(media)
#     assert [] = Migration.base_query() |> repo().all()
#   end
#
#   test "the runner finishes a run in batches" do
#     user = user!()
#     a = cached_remote!(user)
#     b = cached_remote!(user)
#
#     Runner.run(Migration, repo: repo(), async: false, throttle_ms: 0, batch_size: 1)
#
#     assert [_] = holds_of(a)
#     assert [_] = holds_of(b)
#   end
# end
