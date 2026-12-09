defmodule Bonfire.Files.DataMigrations.MigrateWaffleEraFilesTest do
  @moduledoc """
  A media Waffle stored (a `path`, no `file`) gets the Entrepot locator `LegacyWaffleHelpers.legacy_locator/3` builds, so its URL, its local path and its deletion go through its `file` like a new upload's. No file is moved. The uploader comes from `metadata["module"]`, else from what references the row, else from the folder its file is in. A row nothing places, or whose file is missing on Disk, is left as it was.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend
  import Ecto.Query
  import Bonfire.Common.Config, only: [repo: 0]

  alias Bonfire.Files
  alias Bonfire.Files.DataMigrations.MigrateWaffleEraFiles, as: Migration
  alias Bonfire.Files.LegacyWaffleHelpers
  alias Bonfire.Files.Media
  alias Bonfire.Data.Social.Profile
  require Repatch

  alias Bonfire.Files.{
    BannerUploader,
    DocumentUploader,
    EmojiUploader,
    IconUploader,
    ImageUploader,
    InstanceIconUploader,
    VideoUploader
  }

  @disk "Elixir.Entrepot.Storages.Disk"

  defp module_meta(uploader), do: %{"module" => to_string(uploader)}

  # saves a media the way a link is saved (so its pointer exists), then makes it Waffle-era: a Waffle `path`, no `file`
  defp waffle_era_row(creator, ext, opts \\ []) do
    name = Needle.UID.generate()
    path = "#{name}.#{ext}"
    url = "https://example.com/#{name}"
    media_type = Keyword.get(opts, :media_type, "image/png")

    {:ok, media} =
      Media.insert(creator, url, %{id: nil, media_type: media_type, size: 1}, %{
        url: url,
        media_type: media_type
      })

    set =
      [path: path, metadata: Keyword.get(opts, :metadata, %{})] ++
        Keyword.take(opts, [:deleted_at])

    repo().update_all(from(m in Media, where: m.id == ^media.id), set: set)

    # where Waffle put the file, with a thumbnail next to it where there is one
    for {folder, file_ext} <- [{opts[:folder], ext}, {opts[:folder], opts[:thumb]}],
        folder && file_ext do
      dir = "data/uploads/#{opts[:file_creator] || creator.id}/#{folder}"
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "#{name}.#{file_ext}"), "content of #{name}.#{file_ext}")
    end

    on_exit(fn ->
      File.rm_rf!("data/uploads/#{creator.id}")
      # without the option this path is the uploads root itself, which dev shares
      if opts[:file_creator], do: File.rm_rf!("data/uploads/#{opts[:file_creator]}")
    end)

    %{id: media.id, path: path, creator_id: creator.id, name: name, media: media}
  end

  defp attach(creator, row, object), do: Files.attach_media(creator, row.media, object)

  defp reference(user, set),
    do: repo().update_all(from(p in Profile, where: p.id == ^user.id), set: set)

  defp run, do: Migration.base_query() |> repo().all() |> Migration.migrate(repo: repo())

  defp stored(id), do: repo().one(from(m in Media, where: m.id == ^id, select: m.file))

  defp stored_storage(id),
    do:
      repo().one(from(m in Media, where: m.id == ^id, select: fragment("?->>'storage'", m.file)))

  defp stored_thumbnail(id),
    do:
      repo().one(
        from(m in Media,
          where: m.id == ^id,
          select: fragment("?->'metadata'->>'thumbnail'", m.file)
        )
      )

  defp reload(id), do: repo().one(from(m in Media, where: m.id == ^id))

  defp url(uploader, row, version) do
    Files.remote_url(uploader, reload(row.id), version, cache: false)
  end

  # the world: Waffle-era rows with their files, of the kinds the migration places, skips and leaves alone
  defp world do
    [a, b, c, d, e] = for _ <- 1..5, do: fake_user!()

    {:ok, emoji} = Bonfire.Data.Social.Emoji.changeset(%{}) |> repo().insert()

    # placed by `metadata["module"]`
    placed = %{
      image_module:
        waffle_era_row(a, "png", folder: "images", metadata: module_meta(ImageUploader)),
      doc_module:
        waffle_era_row(a, "pdf",
          folder: "docs",
          thumb: "png",
          media_type: "application/pdf",
          metadata: module_meta(DocumentUploader)
        ),
      video_module:
        waffle_era_row(a, "mp4",
          folder: "videos",
          media_type: "video/mp4",
          metadata: module_meta(VideoUploader)
        ),
      soft_deleted:
        waffle_era_row(a, "png",
          folder: "images",
          metadata: module_meta(ImageUploader),
          deleted_at: DateTime.utc_now()
        ),
      # a reference that names another uploader doesn't override the module
      module_wins:
        waffle_era_row(b, "png", folder: "images", metadata: module_meta(ImageUploader)),
      # placed by what references the row
      icon_ref: waffle_era_row(a, "png", folder: "icons"),
      post_img: waffle_era_row(b, "png", folder: "images"),
      post_vid: waffle_era_row(b, "mp4", folder: "videos", media_type: "video/mp4"),
      post_pdf: waffle_era_row(b, "pdf", folder: "docs", media_type: "application/pdf"),
      emoji_att: waffle_era_row(b, "png", folder: "emoji"),
      emoji_type: waffle_era_row(b, "png", folder: "emoji", media_type: "emoji"),
      # placed by the folder: a profile's `image_id` holds avatars' banners and remote actors' images
      prof_image_folder: waffle_era_row(a, "png", folder: "images"),
      prof_banner_folder: waffle_era_row(b, "png", folder: "banners"),
      conflict: waffle_era_row(a, "png", folder: "banners"),
      url_setting: waffle_era_row(a, "png", folder: "instance_icons"),
      lk_a_icon: waffle_era_row(a, "png", folder: "icons"),
      lk_a_banner: waffle_era_row(a, "png", folder: "banners"),
      lk_a_image: waffle_era_row(a, "png", folder: "images"),
      lk_a_doc:
        waffle_era_row(a, "pdf", folder: "docs", thumb: "png", media_type: "application/pdf"),
      lk_a_video:
        waffle_era_row(a, "mp4", folder: "videos", thumb: "jpg", media_type: "video/mp4"),
      lk_b_video: waffle_era_row(b, "mp4", folder: "videos", media_type: "video/mp4"),
      lk_b_image: waffle_era_row(b, "png", folder: "images")
    }

    uploaders = %{
      image_module: ImageUploader,
      doc_module: DocumentUploader,
      video_module: VideoUploader,
      soft_deleted: ImageUploader,
      module_wins: ImageUploader,
      icon_ref: IconUploader,
      post_img: ImageUploader,
      post_vid: VideoUploader,
      post_pdf: DocumentUploader,
      emoji_att: EmojiUploader,
      emoji_type: EmojiUploader,
      prof_image_folder: ImageUploader,
      prof_banner_folder: BannerUploader,
      conflict: BannerUploader,
      url_setting: InstanceIconUploader,
      lk_a_icon: IconUploader,
      lk_a_banner: BannerUploader,
      lk_a_image: ImageUploader,
      lk_a_doc: DocumentUploader,
      lk_a_video: VideoUploader,
      lk_b_video: VideoUploader,
      lk_b_image: ImageUploader
    }

    # not placed
    not_placed = %{
      missing: waffle_era_row(a, "png", metadata: module_meta(ImageUploader)),
      no_folder: waffle_era_row(a, "png"),
      weird_folder: waffle_era_row(a, "png", folder: "weird"),
      # only a profile's `image_id` points at it, and its file isn't in `images` or `banners`
      prof_docs: waffle_era_row(a, "pdf", folder: "docs", media_type: "application/pdf"),
      # a file of another creator's folder
      foreign: waffle_era_row(b, "png", file_creator: a.id, folder: "images"),
      # the same name in two folders
      dup: waffle_era_row(a, "png", folder: "images")
    }

    File.mkdir_p!("data/uploads/#{a.id}/banners")

    File.cp!(
      "data/uploads/#{a.id}/images/#{not_placed.dup.name}.png",
      "data/uploads/#{a.id}/banners/#{not_placed.dup.name}.png"
    )

    # references
    reference(a, icon_id: placed.icon_ref.id, image_id: placed.prof_image_folder.id)
    reference(b, image_id: placed.prof_banner_folder.id)
    reference(c, icon_id: placed.module_wins.id)
    reference(d, icon_id: placed.conflict.id, image_id: placed.conflict.id)
    reference(e, image_id: not_placed.prof_docs.id)
    attach(a, placed.post_img, a)
    attach(a, placed.post_vid, a)
    attach(a, placed.post_pdf, a)
    attach(a, placed.emoji_att, emoji)

    # left alone: a remote path, a row with a file already, a row with no path
    {:ok, remote} =
      Media.insert(
        a,
        "https://example.com/a.png",
        %{id: nil, media_type: "image/png", size: 1},
        %{
          url: "https://example.com/a.png",
          media_type: "image/png"
        }
      )

    kept = waffle_era_row(a, "png", folder: "images", metadata: module_meta(ImageUploader))

    has_file = %Entrepot.Locator{
      id: "data/uploads/already/there.png",
      storage: Entrepot.Storages.Disk,
      metadata: %{}
    }

    repo().update_all(from(m in Media, where: m.id == ^kept.id), set: [file: has_file])
    no_path = waffle_era_row(a, "png", metadata: module_meta(ImageUploader))
    repo().update_all(from(m in Media, where: m.id == ^no_path.id), set: [path: nil])

    %{
      placed: placed,
      uploaders: uploaders,
      not_placed: not_placed,
      remote: remote,
      has_file: kept,
      no_path: no_path
    }
  end

  defp local_content(uploader, row, version \\ :default) do
    uploader |> Files.local_path(reload(row.id), version) |> File.read!()
  end

  test "a Waffle-era media gets the locator of its file, and its URL and path don't change" do
    w = world()

    before_urls =
      Map.new(w.placed, fn {name, row} ->
        up = w.uploaders[name]
        {name, {url(up, row, :default), url(up, row, :thumbnail)}}
      end)

    before_paths =
      Map.new(w.placed, fn {name, row} ->
        {name, Files.local_path(w.uploaders[name], reload(row.id), :default)}
      end)

    run()

    for {name, row} <- w.placed do
      up = w.uploaders[name]
      expected = LegacyWaffleHelpers.legacy_locator(row, up, :default)

      assert %Entrepot.Locator{id: id} = stored(row.id), "#{name} should have a file"
      assert id == expected.id, "#{name}: the id is the one Waffle used"
      assert stored_storage(row.id) == @disk, "#{name}: the storage is stored as a new upload's"

      assert url(up, row, :default) == elem(before_urls[name], 0), "#{name}: URL"

      # a thumbnail on disk keeps its URL. With none, the compat URL pointed at nothing and the locator has no entry, so it has none
      if name in [:doc_module, :lk_a_doc, :lk_a_video] do
        assert url(up, row, :thumbnail) == elem(before_urls[name], 1), "#{name}: thumbnail URL"
      else
        refute url(up, row, :thumbnail), "#{name}: no thumbnail URL"
      end

      assert Files.local_path(up, reload(row.id), :default) == before_paths[name]

      assert local_content(up, row) ==
               "content of #{row.name}.#{Path.extname(row.path) |> String.trim_leading(".")}"

      assert repo().one(from(m in Media, where: m.id == ^row.id, select: m.path)) == row.path
    end

    # a thumbnail on disk is picked up, a version with none gets no entry
    for {name, ext, up} <- [
          {:doc_module, "png", DocumentUploader},
          {:lk_a_doc, "png", DocumentUploader},
          {:lk_a_video, "jpg", VideoUploader}
        ] do
      row = w.placed[name]

      assert stored_thumbnail(row.id) ==
               LegacyWaffleHelpers.legacy_locator(row, up, :thumbnail).id

      assert String.ends_with?(stored_thumbnail(row.id), ".#{ext}")
      assert local_content(up, row, :thumbnail) =~ "content of #{row.name}.#{ext}"
    end

    for name <- [:video_module, :lk_b_video, :post_pdf, :post_vid, :image_module] do
      refute stored_thumbnail(w.placed[name].id), "#{name} has no thumbnail"
    end

    # not placed: no file, and the rows around them are migrated (all of the above)
    for {name, row} <- w.not_placed do
      assert is_nil(stored(row.id)), "#{name} should keep file nil"
      assert repo().one(from(m in Media, where: m.id == ^row.id, select: m.path)) == row.path
    end

    # left alone
    assert is_nil(stored(w.remote.id))
    assert %Entrepot.Locator{id: "data/uploads/already/there.png"} = stored(w.has_file.id)
    assert is_nil(repo().one(from(m in Media, where: m.id == ^w.no_path.id, select: m.path)))
    assert is_nil(stored(w.no_path.id))

    # again changes nothing
    snapshot = Map.new(w.placed, fn {name, row} -> {name, stored(row.id)} end)
    run()
    assert snapshot == Map.new(w.placed, fn {name, row} -> {name, stored(row.id)} end)
  end

  test "the migration is the runner's: a row that raises is skipped and the others of its batch are migrated" do
    a = fake_user!()
    one = waffle_era_row(a, "png", folder: "images", metadata: module_meta(ImageUploader))
    two = waffle_era_row(a, "png", folder: "images", metadata: module_meta(ImageUploader))
    three = waffle_era_row(a, "png", folder: "images", metadata: module_meta(ImageUploader))
    raising = two.id

    Repatch.patch(LegacyWaffleHelpers, :locator, [mode: :local], fn row, definition, placement ->
      if row.id == raising,
        do: raise("a storage error"),
        else: Repatch.real(LegacyWaffleHelpers.locator(row, definition, placement))
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      EctoSparkles.DataMigration.Runner.run(Migration, repo: repo(), async: false)
    end)

    assert %Entrepot.Locator{} = stored(one.id)
    assert is_nil(stored(two.id))
    assert %Entrepot.Locator{} = stored(three.id)
  end
end
