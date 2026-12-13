# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.MoveToStorageTest do
  @moduledoc """
  `Bonfire.Files.move_to_storage/3` copies a media's files (the default one and each version) to another storage and points its locator there. Its id, path and the ids of its versions stay, so everything that links it keeps working.

  The destination is `Bonfire.Files.MoveTestStorage` (Disk under another root), as a move keeps the id and RAM would not.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.Simulation

  alias Bonfire.Common.Repo
  alias Bonfire.Files
  alias Bonfire.Files.{DocumentUploader, ImageUploader, MoveTestStorage}
  alias Bonfire.Files.Media

  # every upload here passes `update_existing: :force`: the same bytes uploaded twice would otherwise share one stored file, and each media here needs its own
  setup do
    Process.put([:bonfire_files, :storage], :local)
    on_exit(fn -> File.rm_rf!(MoveTestStorage.root()) end)

    {:ok, me: fake_user!()}
  end

  defp source_path(id), do: Entrepot.Storages.Disk.path(id)
  defp dest_path(id), do: MoveTestStorage.path(id)

  defp file_ids(%{file: %Entrepot.Locator{id: id, metadata: metadata}}) do
    [id | List.wrap(metadata["thumbnail"] || metadata[:thumbnail])]
  end

  defp storage_of(media), do: Entrepot.storage!(Repo.reload!(media).file)

  test "an image: the destination gets the file, the locator points there, the id and path stay, the source stays",
       %{me: me} do
    {:ok, media} = Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)
    [id] = file_ids(media)
    # cached, so the move has to clear it
    before_url = Files.remote_url(media)
    refute before_url =~ "move_test_storage"
    assert File.exists?(source_path(id))

    assert {:ok, moved} = Files.move_to_storage(media, MoveTestStorage)

    assert moved.id == media.id
    assert moved.path == media.path
    assert moved.file.id == media.file.id
    assert Entrepot.storage!(moved.file) == MoveTestStorage
    assert storage_of(media) == MoveTestStorage

    assert File.read!(dest_path(id)) == File.read!(source_path(id))
    assert Files.remote_url(moved) =~ "move_test_storage"
  end

  # the `max` file and the added definition's file are made by an image tool
  @tag :image_tool
  test "an image with a max file and an added definition: every file is copied, each version's URL is the destination's, and no cached URL stays",
       %{me: me} do
    path = Bonfire.Files.TestImages.solid_png!(800, 2000, color: {10, 120, 200})
    on_exit(fn -> File.rm(path) end)

    {:ok, media} =
      Files.upload(ImageUploader, me, %{path: path, filename: "m.png"}, %{},
        update_existing: :force
      )

    {:ok, media} = Bonfire.Files.AddedVersions.add(media, Bonfire.Files.IconUploader)

    ids =
      [media.file.id | for(k <- ["max", "icon:default"], do: media.file.metadata[k]["id"])]

    assert length(Enum.uniq(ids)) == 3

    # cached, so the move has to clear each
    for version <- [nil, "max", "icon:default"] do
      refute Files.remote_url(nil, media, version) =~ "move_test_storage"
    end

    assert {:ok, moved} = Files.move_to_storage(media, MoveTestStorage)

    for id <- ids, do: assert(File.read!(dest_path(id)) == File.read!(source_path(id)))

    for version <- [nil, "max", "icon:default"] do
      assert Files.remote_url(nil, moved, version) =~ "move_test_storage"
    end
  end

  test "a PDF: the file and its thumbnail are both copied, the locator's metadata is unchanged",
       %{me: me} do
    {:ok, media} = Files.upload(DocumentUploader, me, pdf_file(), %{}, update_existing: :force)
    ids = file_ids(media)

    # the thumbnail is made by `pdftocairo` or `vips`, so it exists only where one of them is installed
    if Enum.any?(
         ["pdftocairo", "vips"],
         &Bonfire.Files.MediaEdit.choose_executable(:thumbnail_pdf, &1)
       ),
       do: assert(length(ids) == 2)

    assert {:ok, moved} = Files.move_to_storage(media, MoveTestStorage)

    for id <- ids, do: assert(File.read!(dest_path(id)) == File.read!(source_path(id)))
    assert moved.file.metadata == media.file.metadata
  end

  test "delete_source: the source files go after the row is updated", %{me: me} do
    {:ok, media} = Files.upload(DocumentUploader, me, pdf_file(), %{}, update_existing: :force)
    ids = file_ids(media)

    assert {:ok, _} = Files.move_to_storage(media, MoveTestStorage, delete_source: true)

    assert storage_of(media) == MoveTestStorage
    for id <- ids, do: refute(File.exists?(source_path(id)))
    for id <- ids, do: assert(File.exists?(dest_path(id)))
  end

  test "delete_source keeps the source files while another live media shares them", %{me: me} do
    {:ok, media} = Files.upload(DocumentUploader, me, pdf_file(), %{}, update_existing: :force)
    # the same bytes again, without :force: this media holds the same stored file
    {:ok, other} = Files.upload(DocumentUploader, fake_user!(), pdf_file())
    assert other.file.id == media.file.id
    ids = file_ids(media)

    assert {:ok, _} = Files.move_to_storage(media, MoveTestStorage, delete_source: true)

    assert storage_of(media) == MoveTestStorage
    for id <- ids, do: assert(File.exists?(source_path(id)))
    for id <- ids, do: assert(File.exists?(dest_path(id)))
  end

  test "a destination that refuses: an error, the row stays, the source stays even with delete_source",
       %{me: me} do
    {:ok, media} = Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)
    [id] = file_ids(media)
    Process.put(:move_test_storage, :error)

    assert {:error, _} = Files.move_to_storage(media, MoveTestStorage, delete_source: true)

    refute storage_of(media) == MoveTestStorage
    assert File.exists?(source_path(id))
  end

  test "a destination that stores fewer bytes: an error, the row stays, its copy is removed, the source stays",
       %{me: me} do
    {:ok, media} = Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)
    [id] = file_ids(media)
    Process.put(:move_test_storage, :truncate)

    assert {:error, _} = Files.move_to_storage(media, MoveTestStorage, delete_source: true)

    refute storage_of(media) == MoveTestStorage
    assert File.exists?(source_path(id))
    refute File.exists?(dest_path(id))

    # and a run that works afterwards moves it
    Process.delete(:move_test_storage)
    assert {:ok, _} = Files.move_to_storage(Repo.reload!(media), MoveTestStorage)
    assert File.read!(dest_path(id)) == File.read!(source_path(id))
  end

  test "moving a media that is already there is a no-op", %{me: me} do
    {:ok, media} = Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)
    {:ok, moved} = Files.move_to_storage(media, MoveTestStorage)
    [id] = file_ids(moved)
    %{mtime: mtime} = File.stat!(dest_path(id), time: :posix)

    # a second move would fail on this
    Process.put(:move_test_storage, :error)
    assert {:ok, again} = Files.move_to_storage(Repo.reload!(moved), MoveTestStorage)

    assert again.id == media.id
    assert %{mtime: ^mtime} = File.stat!(dest_path(id), time: :posix)
  end

  describe "move_all_to_storage/2" do
    @fast [batch_size: 2, throttle_ms: 0]

    defp upload_images(me, count) do
      for _ <- 1..count do
        {:ok, media} = Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)
        media
      end
    end

    test "moves the media not on the destination, leaves the others, and counts", %{me: me} do
      [a, b, c, d, e] = upload_images(me, 5)
      # two are there already
      for media <- [d, e], do: {:ok, _} = Files.move_to_storage(media, MoveTestStorage)

      %{mtime: mtime} = File.stat!(dest_path(hd(file_ids(d))), time: :posix)

      assert {:ok, %{moved: 3, failed: []}} = Files.move_all_to_storage(MoveTestStorage, @fast)

      for media <- [a, b, c, d, e], do: assert(storage_of(media) == MoveTestStorage)
      assert %{mtime: ^mtime} = File.stat!(dest_path(hd(file_ids(d))), time: :posix)

      # nothing left to move
      assert {:ok, %{moved: 0, failed: []}} = Files.move_all_to_storage(MoveTestStorage, @fast)
    end

    test "a media that fails does not stop the others, is reported, and a second run moves only it",
         %{me: me} do
      [a, b, c] = upload_images(me, 3)
      [id] = file_ids(b)
      bytes = File.read!(source_path(id))
      File.rm!(source_path(id))

      assert {:ok, %{moved: 2, failed: [{failed_id, _reason}]}} =
               Files.move_all_to_storage(MoveTestStorage, @fast)

      assert failed_id == b.id
      assert storage_of(a) == MoveTestStorage
      assert storage_of(c) == MoveTestStorage
      refute storage_of(b) == MoveTestStorage

      File.write!(source_path(id), bytes)
      assert {:ok, %{moved: 1, failed: []}} = Files.move_all_to_storage(MoveTestStorage, @fast)
      assert storage_of(b) == MoveTestStorage
    end

    test "a limit moves only that many, and a run again continues where it stopped", %{me: me} do
      medias = upload_images(me, 3)

      assert {:ok, %{moved: 2}} =
               Files.move_all_to_storage(MoveTestStorage, [limit: 2] ++ @fast)

      assert Enum.count(medias, &(storage_of(&1) == MoveTestStorage)) == 2

      assert {:ok, %{moved: 1}} = Files.move_all_to_storage(MoveTestStorage, @fast)
      assert Enum.all?(medias, &(storage_of(&1) == MoveTestStorage))
    end

    test "a creator_id moves only that creator's media", %{me: me} do
      other = fake_user!()
      [mine] = upload_images(me, 1)
      [theirs] = upload_images(other, 1)

      assert {:ok, %{moved: 1}} =
               Files.move_all_to_storage(MoveTestStorage, [creator_id: me.id] ++ @fast)

      assert storage_of(mine) == MoveTestStorage
      refute storage_of(theirs) == MoveTestStorage
    end

    test "delete_source is passed on", %{me: me} do
      [media] = upload_images(me, 1)
      [id] = file_ids(media)

      assert {:ok, %{moved: 1}} =
               Files.move_all_to_storage(MoveTestStorage, [delete_source: true] ++ @fast)

      refute File.exists?(source_path(id))
      assert File.exists?(dest_path(id))
    end
  end

  describe "switching the storage of new uploads" do
    # stands in for `ExAws`: reads what an upload sends, as ExAws would, and says what it got
    defmodule AcceptingS3 do
      def request(op, opts \\ [])

      def request(%ExAws.S3.Upload{} = op, _opts) do
        send(Application.get_env(:bonfire_files, :move_test_pid), {:s3_upload, op.path})
        Enum.each(op.src, & &1)
        {:ok, %{}}
      end

      def request(_op, _opts), do: {:ok, %{}}
    end

    test "an upload after the switch goes to S3, one before stays readable on Disk, a moved one stays readable",
         %{me: me} do
      Application.put_env(:bonfire_files, :move_test_pid, self())
      previous = Application.get_env(:entrepot, Entrepot.Storages.S3, [])

      Application.put_env(
        :entrepot,
        Entrepot.Storages.S3,
        previous
        |> Keyword.put(:ex_aws_module, AcceptingS3)
        |> Keyword.put_new(:bucket, "test-bucket")
        # so no credential lookup reaches for the network
        |> Keyword.put(:access_key_id, "test")
        |> Keyword.put(:secret_access_key, "test")
      )

      on_exit(fn -> Application.put_env(:entrepot, Entrepot.Storages.S3, previous) end)

      [before_switch, moved] =
        for _ <- 1..2,
            do:
              elem(Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force), 1)

      {:ok, _} = Files.move_to_storage(moved, MoveTestStorage)
      [before_id] = file_ids(before_switch)

      Process.put([:bonfire_files, :storage], :s3)

      assert {:ok, after_switch} =
               Files.upload(ImageUploader, me, image_file(), %{}, update_existing: :force)

      stored = Repo.reload!(after_switch)
      assert Entrepot.storage!(stored.file) == Entrepot.Storages.S3
      assert_received {:s3_upload, key}
      assert key == stored.file.id

      assert storage_of(before_switch) == Entrepot.Storages.Disk
      assert File.exists?(source_path(before_id))
      assert Files.remote_url(Repo.reload!(before_switch)) =~ before_id

      assert storage_of(moved) == MoveTestStorage
      assert Files.remote_url(Repo.reload!(moved)) =~ "move_test_storage"
    end
  end

  test "a media with no file is an error and untouched", %{me: me} do
    {:ok, media} =
      Files.save_url_as_media(me, "https://example.com/some.png", %{media_type: "image/png"})

    assert {:error, :no_file} = Files.move_to_storage(media, MoveTestStorage)
    assert %Media{file: nil} = Repo.reload!(media)
  end
end
