# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.OriginalHashDedupeTest do
  @moduledoc """
  An upload whose original bytes (and definition) were uploaded before gets its own Media row holding the file already stored: no transforms and no storage write. `Media.get_by_original_hash/2` is the lookup. A Media with no recorded hash is never matched.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation
  import Ecto.Query
  require Repatch

  alias Bonfire.Files
  alias Bonfire.Files.{IconUploader, ImageUploader, Media}

  defp sha256_of(path),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  defp stored_files(creator),
    do: Path.wildcard("data/uploads/#{creator.id}/**/*") |> Enum.filter(&File.regular?/1)

  defp user! do
    user = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{user.id}") end)
    user
  end

  defp upload!(user, module, file, attrs \\ %{}, opts \\ []) do
    assert {:ok, media} = Files.upload(module, user, file, attrs, opts)
    media
  end

  defp repo_queries_while(fun) do
    repo = Bonfire.Common.Config.repo()
    event = repo.config()[:telemetry_prefix] ++ [:query]
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test_pid, do: send(test_pid, {handler_id, query})
      end,
      nil
    )

    try do
      {fun.(), drain_queries(handler_id, [])}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_queries(handler_id, acc) do
    receive do
      {^handler_id, query} -> drain_queries(handler_id, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "Media.get_by_original_hash/2" do
    test "finds the Media of the same hash and definition, with its file locator" do
      a = upload!(user!(), ImageUploader, image_with_exif_file())
      hash = sha256_of(image_with_exif_file().path)

      assert {:ok, found} = Media.get_by_original_hash(hash, ImageUploader)
      assert found.id == a.id
      assert %Entrepot.Locator{} = found.file
      assert found.file.id == a.file.id
    end

    test "does not find it for the same hash under another definition" do
      upload!(user!(), ImageUploader, image_with_exif_file())
      hash = sha256_of(image_with_exif_file().path)

      assert {:error, :not_found} = Media.get_by_original_hash(hash, IconUploader)
    end

    test "does not find a soft-deleted Media" do
      a = upload!(user!(), ImageUploader, image_with_exif_file())
      hash = sha256_of(image_with_exif_file().path)
      assert {:ok, _} = Media.get_by_original_hash(hash, ImageUploader)

      assert {:ok, _} = Media.soft_delete(a)

      assert {:error, :not_found} = Media.get_by_original_hash(hash, ImageUploader)
    end

    test "does not find a Media with no file (a remote one)" do
      me = fake_user!()
      url = "https://example.com/remote-with-hash.png"
      hash = "sha256:" <> String.duplicate("ab", 32)

      {:ok, media} =
        Media.insert(
          me,
          url,
          %{
            id: nil,
            media_type: "image/png",
            size: 1,
            module: ImageUploader,
            original_hash: hash
          },
          %{url: url, media_type: "image/png"}
        )

      assert media.metadata["original_hash"] == hash or media.metadata[:original_hash] == hash

      assert {:error, :not_found} = Media.get_by_original_hash(hash, ImageUploader)
    end

    test "is sent as an equality on the hash and the definition, on live rows, with no LIMIT" do
      assert {{:error, :not_found}, queries} =
               repo_queries_while(fn ->
                 Media.get_by_original_hash(
                   "sha256:" <> String.duplicate("cd", 32),
                   ImageUploader
                 )
               end)

      assert [query] = Enum.filter(queries, &(&1 =~ "original_hash"))
      assert query =~ "->>'original_hash' = "
      assert query =~ "->>'module' = "
      assert query =~ "deleted_at\" IS NULL"
      refute query =~ "LIMIT"
      refute query =~ "ORDER BY"
    end
  end

  describe "uploading the same bytes again" do
    setup do
      a_user = user!()
      b_user = user!()
      pid = self()

      Repatch.patch(ImageUploader, :prepare, [mode: :local], fn args ->
        send(pid, :prepared)
        Repatch.real(ImageUploader.prepare(args))
      end)

      {:ok, a_user: a_user, b_user: b_user}
    end

    defp prepare_calls(acc \\ 0) do
      receive do
        :prepared -> prepare_calls(acc + 1)
      after
        0 -> acc
      end
    end

    test "any user gets their own row holding the one stored file, with no transform and no write",
         %{a_user: a_user, b_user: b_user} do
      a = upload!(a_user, ImageUploader, image_with_exif_file())
      assert prepare_calls() == 1
      a_files = stored_files(a_user)
      assert [_] = a_files

      b = upload!(b_user, ImageUploader, image_with_exif_file())

      refute b.id == a.id
      assert b.creator_id == b_user.id
      assert a.creator_id == a_user.id
      assert b.file.id == a.file.id

      # no storage write: B's folder has nothing, A's has what it had
      assert [] = stored_files(b_user)
      assert stored_files(a_user) == a_files
      # no transform
      assert prepare_calls() == 0

      # B's URL and path serve A's file
      assert Files.remote_url(ImageUploader, b) == Files.remote_url(ImageUploader, a)
      assert Files.local_path(ImageUploader, b) == Files.local_path(ImageUploader, a)
      assert File.exists?(Files.local_path(ImageUploader, b))

      # the stored file's size and type, and the hash stays on A's row
      assert {:ok, b_row} = Media.one(id: b.id)
      assert b_row.size == a.size
      assert b_row.media_type == a.media_type
      assert b_row.metadata["module"] == to_string(ImageUploader)
      refute Map.has_key?(b_row.metadata, "original_hash")
    end

    test "B's own metadata is on B's row, not A's", %{a_user: a_user, b_user: b_user} do
      a = upload!(a_user, ImageUploader, image_with_exif_file())

      b =
        upload!(b_user, ImageUploader, image_with_exif_file(), %{metadata: %{"alt" => "B's alt"}})

      assert {:ok, b_row} = Media.one(id: b.id)
      assert {:ok, a_row} = Media.one(id: a.id)
      assert b_row.metadata["alt"] == "B's alt"
      refute a_row.metadata["alt"]
    end

    test "the same bytes under another definition make a new file", %{
      a_user: a_user,
      b_user: b_user
    } do
      a = upload!(a_user, ImageUploader, image_with_exif_file())
      b = upload!(b_user, IconUploader, image_with_exif_file())

      refute b.file.id == a.file.id
      assert [_] = stored_files(b_user)
    end

    test "control: different bytes with the same name make a new file", %{
      a_user: a_user,
      b_user: b_user
    } do
      a = upload!(a_user, ImageUploader, image_with_exif_file())
      other = %{icon_file() | filename: image_with_exif_file().filename}
      b = upload!(b_user, ImageUploader, other)

      refute b.file.id == a.file.id
      assert [_] = stored_files(b_user)
    end

    test "control: bytes the definition now refuses are refused, not reused", %{
      a_user: a_user,
      b_user: b_user
    } do
      upload!(a_user, ImageUploader, image_with_exif_file())

      # a limit of 100 bytes, under the fixture's size
      Process.put([:bonfire_files, :max_user_images_file_size], 0.0001)

      assert {:error, _} = Files.upload(ImageUploader, b_user, image_with_exif_file())
      assert [] = stored_files(b_user)
    end

    test "update_existing: :force stores the file again", %{a_user: a_user, b_user: b_user} do
      a = upload!(a_user, ImageUploader, image_with_exif_file())
      b = upload!(b_user, ImageUploader, image_with_exif_file(), %{}, update_existing: :force)

      refute b.file.id == a.file.id
      assert [_] = stored_files(b_user)
    end
  end

  describe "a Media with no recorded hash (uploaded before hashes were recorded)" do
    test "is not found by the lookup, and a new upload of its bytes is stored as usual" do
      a_user = user!()
      b_user = user!()
      a = upload!(a_user, ImageUploader, image_with_exif_file())
      hash = sha256_of(image_with_exif_file().path)

      Bonfire.Common.Config.repo().update_all(
        from(m in Media, where: m.id == ^a.id),
        set: [metadata: %{"module" => to_string(ImageUploader)}]
      )

      assert {:error, :not_found} = Media.get_by_original_hash(hash, ImageUploader)

      b = upload!(b_user, ImageUploader, image_with_exif_file())
      refute b.file.id == a.file.id
    end
  end
end
