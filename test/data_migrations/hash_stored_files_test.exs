defmodule Bonfire.Files.DataMigrations.HashStoredFilesTest do
  @moduledoc """
  A Media uploaded before hashes were recorded, whose definition stores the uploaded bytes unchanged (documents, on Disk), gets the `original_hash` of its stored file, so a new upload of the same bytes reuses it. Definitions that transform the file are left alone: their stored bytes are not the original's.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  import Ecto.Query
  import Bonfire.Common.Config, only: [repo: 0]
  import Bonfire.Files.Simulation

  alias Bonfire.Files
  alias Bonfire.Files.DataMigrations.HashStoredFiles, as: Migration
  alias Bonfire.Files.{DocumentUploader, ImageUploader, Media}
  alias EctoSparkles.DataMigration.Runner

  defp sha256_of(path),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

  defp user! do
    user = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{user.id}") end)
    user
  end

  # an upload as it was stored before hashes were recorded: no `original_hash` key
  defp old_upload!(user, module, file) do
    assert {:ok, media} = Files.upload(module, user, file, %{})

    repo().update_all(
      from(m in Media,
        where: m.id == ^media.id,
        update: [set: [metadata: fragment("? - 'original_hash'", m.metadata)]]
      ),
      []
    )

    media
  end

  defp hash_of(media),
    do:
      repo().one(
        from(m in Media,
          where: m.id == ^media.id,
          select: fragment("?->>'original_hash'", m.metadata)
        )
      )

  defp run, do: Migration.base_query() |> repo().all() |> Migration.migrate(repo: repo())

  test "a PDF upload with no hash gets the hash of its bytes" do
    media = old_upload!(user!(), DocumentUploader, pdf_file())
    assert is_nil(hash_of(media))

    run()

    assert hash_of(media) == sha256_of(pdf_file().path)
  end

  test "an image upload with no hash is left alone: its stored bytes are not the original's" do
    media = old_upload!(user!(), ImageUploader, image_with_exif_file())

    run()

    assert is_nil(hash_of(media))
  end

  test "a row on another storage is left alone" do
    media = old_upload!(user!(), DocumentUploader, pdf_file())

    repo().update_all(
      from(m in Media,
        where: m.id == ^media.id,
        update: [
          set: [
            file:
              fragment("jsonb_set(?, '{storage}', '\"Elixir.Entrepot.Storages.RAM\"')", m.file)
          ]
        ]
      ),
      []
    )

    run()

    assert is_nil(hash_of(media))
  end

  test "a row whose file is missing is left alone and logged, the others are still done" do
    user = user!()
    missing = old_upload!(user, DocumentUploader, pdf_file())
    other = old_upload!(user, DocumentUploader, text_file())
    File.rm!(Entrepot.Upload.path(missing.file))

    log = ExUnit.CaptureLog.capture_log(fn -> run() end)

    assert is_nil(hash_of(missing))
    assert hash_of(other) == sha256_of(text_file().path)
    assert log =~ missing.id
  end

  test "run twice: the second run selects nothing and changes nothing" do
    media = old_upload!(user!(), DocumentUploader, pdf_file())

    run()
    hash = hash_of(media)
    assert hash

    assert [] = Migration.base_query() |> repo().all()
    run()
    assert hash_of(media) == hash
  end

  test "a run cut after one batch finishes on the next run" do
    user = user!()
    one = old_upload!(user, DocumentUploader, pdf_file())
    two = old_upload!(user, DocumentUploader, text_file())

    Migration.base_query() |> limit(1) |> repo().all() |> Migration.migrate(repo: repo())
    assert Enum.count([one, two], &hash_of/1) == 1

    Runner.run(Migration, repo: repo(), async: false, throttle_ms: 0, batch_size: 1)

    assert hash_of(one) == sha256_of(pdf_file().path)
    assert hash_of(two) == sha256_of(text_file().path)
  end

  test "a row that reuses another row's file does not take the hash a second time" do
    a_user = user!()
    # B reuses A's file (one stored file, two rows); neither has a hash
    a = old_upload!(a_user, DocumentUploader, pdf_file())
    assert {:ok, b} = Files.upload(DocumentUploader, user!(), pdf_file())

    # B's upload found A's hash gone (the key was removed above), so it stored again: give B A's file by hand
    repo().update_all(from(m in Media, where: m.id == ^b.id), set: [file: a.file])

    repo().update_all(
      from(m in Media,
        where: m.id == ^b.id,
        update: [set: [metadata: fragment("? - 'original_hash'", m.metadata)]]
      ),
      []
    )

    run()

    hashed = Enum.count([a, b], &hash_of/1)
    assert hashed == 1
    assert {:ok, _} = Media.get_by_original_hash(sha256_of(pdf_file().path), DocumentUploader)
  end

  test "after the run, a new upload of the same PDF by another user reuses the old row's file" do
    a = old_upload!(user!(), DocumentUploader, pdf_file())

    run()

    assert {:ok, b} = Files.upload(DocumentUploader, user!(), pdf_file())
    assert b.file.id == a.file.id
  end

  test "the run is throttled and bounded" do
    config = Migration.config()

    assert config.throttle_ms > 0
    assert config.batch_size > 0 and config.batch_size <= 100
  end
end
