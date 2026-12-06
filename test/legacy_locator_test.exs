# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.LegacyLocatorTest do
  @moduledoc """
  `LegacyWaffleHelpers.legacy_locator/3` builds the `%Entrepot.Locator{}` of a file Waffle stored: `data/uploads/<creator_id>/<prefix_dir>/<name>.<ext>`, with the extension each version's file had (frozen, so it doesn't depend on the tools installed now).
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Files.LegacyWaffleHelpers
  alias Bonfire.Files.Media

  alias Bonfire.Files.{
    BannerUploader,
    DocumentUploader,
    EmojiUploader,
    IconUploader,
    ImageUploader,
    InstanceIconUploader,
    VideoUploader
  }

  @creator_id "01JCREATORIDTESTLEGACY00001"

  # {uploader, version, the extension of the stored path, the frozen extension of that version's file}
  @cases [
    {ImageUploader, :default, "png", "png"},
    {BannerUploader, :default, "jpg", "jpg"},
    {IconUploader, :default, "webp", "webp"},
    {InstanceIconUploader, :default, "png", "png"},
    {EmojiUploader, :default, "gif", "gif"},
    {VideoUploader, :default, "mp4", "mp4"},
    {DocumentUploader, :default, "pdf", "pdf"},
    {DocumentUploader, :thumbnail, "pdf", "png"},
    {VideoUploader, :thumbnail, "mp4", "jpg"}
  ]

  defp media(ext, creator_id \\ @creator_id),
    do: %Media{id: Needle.UID.generate(), creator_id: creator_id, path: "abc.#{ext}"}

  for {uploader, version, path_ext, ext} <- @cases do
    test "#{inspect(uploader)} #{inspect(version)}: the id is where Waffle stored the file" do
      uploader = unquote(uploader)
      media = media(unquote(path_ext))

      assert %Entrepot.Locator{id: id} =
               LegacyWaffleHelpers.legacy_locator(media, uploader, unquote(version))

      assert id == "data/uploads/#{@creator_id}/#{uploader.prefix_dir()}/abc.#{unquote(ext)}"

      # the same dir the uploader gives new files
      assert id ==
               Path.join(
                 uploader.storage_dir(unquote(version), {nil, %{creator_id: @creator_id}}),
                 "abc.#{unquote(ext)}"
               )
    end
  end

  test "a nil version is :default" do
    assert LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, nil) ==
             LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, :default)

    refute is_nil(LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, nil))
  end

  test "the storage is Disk when none is configured" do
    assert %Entrepot.Locator{storage: Entrepot.Storages.Disk} =
             LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, :default)
  end

  test "the storage is S3 when configured" do
    Process.put([:bonfire_files, :storage], :s3)

    assert %Entrepot.Locator{storage: Entrepot.Storages.S3} =
             LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, :default)
  end

  test "a remote path gives nil" do
    media = %Media{
      id: Needle.UID.generate(),
      creator_id: @creator_id,
      path: "https://x.example/a.png"
    }

    assert is_nil(LegacyWaffleHelpers.legacy_locator(media, ImageUploader, :default))
  end

  test "an unknown version gives nil" do
    assert is_nil(LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, :thumbnail))
    assert is_nil(LegacyWaffleHelpers.legacy_locator(media("png"), ImageUploader, :nope))
  end

  test "a nil creator_id gives the `_` dir" do
    assert %Entrepot.Locator{id: "data/uploads/_/images/abc.png"} =
             LegacyWaffleHelpers.legacy_locator(media("png", nil), ImageUploader, :default)
  end
end
