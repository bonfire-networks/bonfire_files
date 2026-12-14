# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Test do
  use Bonfire.DataCase, async: true
  @moduletag :backend

  import Bonfire.Files.Simulation
  import Ecto.Query, only: [from: 2]

  alias Bonfire.Common.Simulation
  alias Bonfire.Files

  alias Bonfire.Files.DocumentUploader
  alias Bonfire.Files.IconUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.EmojiUploader

  alias Bonfire.Files.Media

  # describe "list_by_parent" do
  #   test "returns a list of uploads for a parent" do
  #     uploads =
  #       for _ <- 1..5 do
  #         creator = fake_user!()

  #         {:ok, upload} = 
  #           Files.upload(Bonfire.Files.IconUploader, creator, icon_file(), %{})

  #         upload
  #       end 

  #     assert Enum.count(uploads) == Enum.count(Files.list_by_parent(comm))
  #   end
  # end

  describe "one" do
    test "fails when given a missing ID" do
      assert {:error, :not_found} = Media.one(id: Simulation.uid())
    end
  end

  describe "upload" do
    test "creates a file upload" do
      assert {:ok, upload} = fake_upload(icon_file())
      assert upload.media_type == "image/png"
      assert upload.path || Bonfire.Common.Media.media_url(upload)
      assert upload.size

      assert {:ok, fetched_upload} = Media.one(id: upload.id)
      assert upload.id == fetched_upload.id
    end

    test "fails when the file is a disallowed type" do
      # FIXME: path
      file = %{
        path: Path.expand("fixtures/not-a-virus.exe", __DIR__),
        filename: "not-a-virus.exe"
      }

      assert {:error, %Bonfire.Fail{}} = Files.upload(IconUploader, fake_user!(), file)
    end

    test "fails when the upload is a missing file" do
      file = %{path: "missing.gif", filename: "missing.gif"}
      assert {:error, _} = fake_upload(file)
    end

    test "can define a custom emoji" do
      me = fake_user!()

      label = "test custom emoji"
      shortcode = ":test:"

      {:ok, context} = Bonfire.Files.EmojiUploader.add_emoji(me, icon_file(), label, shortcode)
      me = current_user(context)

      assert emoji =
               Bonfire.Common.Settings.get([:custom_emoji, shortcode], nil, me)

      #  |> debug("emoji")

      assert File.exists?(String.trim_leading(emoji[:url] || "", "/")) or
               emoji[:url] =~ "/files/redir/" or
               Bonfire.Common.Media.emoji_url(emoji)
    end
  end

  describe "original hash" do
    defp sha256_of(path),
      do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, File.read!(path)), case: :lower)

    test "records the hash of the original bytes, not of the stored file" do
      fixture = image_with_exif_file().path
      assert {:ok, upload} = Files.upload(ImageUploader, fake_user!(), image_with_exif_file())

      # the precondition: the image definition changes the bytes (it strips the EXIF), so a hash equal to the fixture's is the original's
      stored = Files.local_path(ImageUploader, upload)
      assert File.read!(stored) != File.read!(fixture)

      assert {:ok, reloaded} = Media.one(id: upload.id)
      assert reloaded.metadata["original_hash"] == sha256_of(fixture)
      refute reloaded.metadata["original_hash"] == sha256_of(stored)
    end

    test "control: an upload that fails validation records nothing and leaves no row" do
      file = %{
        path: Path.expand("fixtures/not-a-virus.exe", __DIR__),
        filename: "not-a-virus.exe"
      }

      assert {:error, _} = Files.upload(IconUploader, fake_user!(), file)

      hash = sha256_of(file.path)

      refute Bonfire.Common.Config.repo().exists?(
               from(m in Media, where: fragment("?->>'original_hash' = ?", m.metadata, ^hash))
             )
    end

    test "the lookup index exists" do
      assert %{rows: [[indexdef]]} =
               Bonfire.Common.Config.repo().query!(
                 "SELECT indexdef FROM pg_indexes WHERE indexname = 'bonfire_files_media_original_hash_index'"
               )

      assert indexdef =~ "original_hash"
    end
  end

  describe "remote_url" do
    test "returns the remote URL for an upload" do
      assert {:ok, upload} = Files.upload(DocumentUploader, fake_user!(), text_file())

      assert url = Files.remote_url(DocumentUploader, upload)
      assert url =~ "/docs/"

      assert url =
               Files.remote_url(DocumentUploader, upload, nil, permanent: true)
               |> IO.inspect(label: "upload redir url")

      assert url =~ "/files/redir/"

      # Bonfire.Files.Web.UploadRedirectController.maybe_redirect_url(url, DocumentUploader.storage())
    end
  end

  describe "soft_delete" do
    test "updates the deletion date of the upload, leaves files in place" do
      assert {:ok, upload} = Files.upload(IconUploader, fake_user!(), icon_file())

      if path = Files.local_path(IconUploader, upload) do
        assert File.exists?(path)
      end || assert Bonfire.Common.Media.avatar_url(upload)

      refute upload.deleted_at
      assert {:ok, deleted_upload} = Media.soft_delete(upload)
      assert deleted_upload.deleted_at

      if path = Files.local_path(IconUploader, upload) do
        assert File.exists?(path)
      end

      # assert Bonfire.Common.Media.media_url(upload)
    end
  end

  describe "save_url_as_media" do
    test "creates a Media record for a remote URL without downloading" do
      me = fake_user!()
      url = "https://example.com/image.jpg"

      assert {:ok, media} =
               Files.save_url_as_media(me, url, %{
                 metadata: %{"label" => "A caption", "alt" => "Alt text", "primary_image" => true}
               })

      assert media.path == url
      assert media.metadata["label"] == "A caption"
      assert media.metadata["alt"] == "Alt text"

      # the cover flag is not stored on the media: it is on the returned struct, and goes to the link row when attached
      assert media.primary_image == true
      refute Map.has_key?(media.metadata, "primary_image")
    end

    test "deduplicates: returns existing Media on second call with same URL" do
      me = fake_user!()
      url = "https://example.com/dedup.jpg"

      assert {:ok, first} = Files.save_url_as_media(me, url)
      assert {:ok, second} = Files.save_url_as_media(me, url)
      assert first.id == second.id
    end
  end

  describe "maybe_fetch_and_save" do
    # The dedup has to happen BEFORE the unfurl, or a link that already reached us with its metadata (as an AP attachment) gets fetched all over again when the same URL turns up in the post body. `Media.get_by_url/1` is what knows the variants a URL can arrive as.
    test "reuses an existing Media rather than fetching, for a URL that only differs by tracking params" do
      me = fake_user!()
      url = "https://example.com/described/article"

      assert {:ok, existing} =
               Files.save_url_as_media(me, url, %{
                 media_type: "link",
                 metadata: %{"label" => "Described By The Sender"}
               })

      reused = Media.maybe_fetch_and_save(me, url <> "?utm_source=newsletter")

      assert %Media{id: id} = reused
      assert id == existing.id

      assert Media.media_label(reused) == "Described By The Sender",
             "reusing means keeping what we already knew, not overwriting it with a re-fetch"
    end

    test "reuses an existing Media for the exact same URL" do
      me = fake_user!()
      url = "https://example.com/exact/article"

      assert {:ok, existing} = Files.save_url_as_media(me, url, %{media_type: "link"})

      assert %Media{id: id} = Media.maybe_fetch_and_save(me, url)
      assert id == existing.id
    end
  end

  describe "hard_delete" do
    test "removes the upload, including files" do
      assert {:ok, upload} = Files.upload(ImageUploader, fake_user!(), icon_file())

      if path = Files.local_path(ImageUploader, upload) do
        assert File.exists?(path)
        true
      end || assert Bonfire.Common.Media.image_url(upload)

      assert {:ok, _} = Media.hard_delete(ImageUploader, upload, skip_boundary_check: true)

      if path = Files.local_path(ImageUploader, upload) do
        refute File.exists?(path)
      end

      assert {:error, _} = Media.one(id: upload.id)
      # refute Bonfire.Common.Media.image_url(upload)
    end

    test "of a user's avatar keeps their profile, with no avatar" do
      %{user: user, upload: upload} = fake_user_with_avatar!()
      name = Bonfire.Common.Repo.get!(Bonfire.Data.Social.Profile, user.id).name
      assert Bonfire.Common.Repo.get!(Bonfire.Data.Social.Profile, user.id).icon_id == upload.id

      assert {:ok, _} = Media.hard_delete(IconUploader, upload, current_user: user)

      assert %{name: ^name, icon_id: nil} =
               Bonfire.Common.Repo.get(Bonfire.Data.Social.Profile, user.id)
    end

    test "of a user's banner keeps their profile, with no banner" do
      user = fake_user!()
      name = Bonfire.Common.Repo.get!(Bonfire.Data.Social.Profile, user.id).name
      assert {:ok, upload} = Files.upload(ImageUploader, user, image_file())
      assert {:ok, _} = Bonfire.Me.Profiles.set_profile_image(:banner, user, upload)
      assert Bonfire.Common.Repo.get!(Bonfire.Data.Social.Profile, user.id).image_id == upload.id

      assert {:ok, _} = Media.hard_delete(ImageUploader, upload, current_user: user)

      assert %{name: ^name, image_id: nil} =
               Bonfire.Common.Repo.get(Bonfire.Data.Social.Profile, user.id)
    end
  end
end
