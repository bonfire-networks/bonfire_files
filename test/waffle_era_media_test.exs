# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.WaffleEraMediaTest do
  @moduledoc """
  A `Media` stored by Waffle has a `path` (a file name) and no `file`. Its URL and its deletion go through the uploader's Waffle `url/2` and `delete/1`, with its file under `data/uploads/<creator_id>/<prefix_dir>/`.
  """
  use Bonfire.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Files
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

  # {uploader, the extension of the stored file}
  @uploaders [
    {ImageUploader, "png"},
    {BannerUploader, "png"},
    {IconUploader, "png"},
    {InstanceIconUploader, "png"},
    {EmojiUploader, "png"},
    {DocumentUploader, "pdf"},
    {VideoUploader, "mp4"}
  ]

  defp waffle_era_media(uploader, ext) do
    creator = fake_user!()
    name = Needle.UID.generate()
    dir = "data/uploads/#{creator.id}/#{uploader.prefix_dir()}"
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!("data/uploads/#{creator.id}") end)

    media = %Media{
      id: Needle.UID.generate(),
      creator_id: creator.id,
      path: "#{name}.#{ext}",
      media_type: "application/octet-stream",
      size: 1
    }

    {creator, media, name, dir}
  end

  for {uploader, ext} <- @uploaders do
    describe "#{inspect(uploader)}" do
      test "the URL of its Waffle-era media is the path its file was stored at" do
        {_creator, media, name, dir} = waffle_era_media(unquote(uploader), unquote(ext))
        File.write!(Path.join(dir, "#{name}.#{unquote(ext)}"), "x")

        assert Files.remote_url(unquote(uploader), media, :default) ==
                 "/#{dir}/#{name}.#{unquote(ext)}"
      end

      test "the local path of its Waffle-era media is its file on disk" do
        {_creator, media, name, dir} = waffle_era_media(unquote(uploader), unquote(ext))
        File.write!(Path.join(dir, "#{name}.#{unquote(ext)}"), "x")

        path = Files.local_path(unquote(uploader), media, :default)

        assert is_binary(path)
        assert File.read!(path) == "x"
      end

      test "delete_files removes the file of its Waffle-era media" do
        {creator, media, name, dir} = waffle_era_media(unquote(uploader), unquote(ext))
        file = Path.join(dir, "#{name}.#{unquote(ext)}")
        File.write!(file, "x")

        result = Files.delete_files(unquote(uploader), media, current_user: creator)

        refute File.exists?(file), "delete_files returned #{inspect(result)}"
      end
    end
  end

  test "the local path of a Waffle-era version with no file on disk is that of the locator" do
    {_creator, media, name, dir} = waffle_era_media(DocumentUploader, "pdf")
    File.write!(Path.join(dir, "#{name}.pdf"), "x")

    locator =
      Bonfire.Files.LegacyWaffleHelpers.legacy_locator(media, DocumentUploader, :thumbnail)

    path = Files.local_path(DocumentUploader, media, :thumbnail)

    assert path == Files.local_path(nil, locator, :default)
    refute File.exists?(path || "")
  end

  test "delete_files removes a Waffle-era document with no thumbnail on disk" do
    {creator, media, name, dir} = waffle_era_media(DocumentUploader, "pdf")
    file = Path.join(dir, "#{name}.pdf")
    File.write!(file, "x")

    assert :ok = Files.delete_files(DocumentUploader, media, current_user: creator)
    refute File.exists?(file)
  end

  # the extension of a thumbnail is frozen:it doesn't depend on the tools installed now
  test "the thumbnail URL of a Waffle-era document is built with no tool to make one" do
    for tool <- ["pdftocairo", "vips"],
        do: Process.put([:bonfire_files, :choose_executable, tool], false)

    {_creator, media, name, dir} = waffle_era_media(DocumentUploader, "pdf")
    File.write!(Path.join(dir, "#{name}.png"), "x")

    assert Files.remote_url(DocumentUploader, media, :thumbnail) == "/#{dir}/#{name}.png"
  end

  test "the thumbnail URL of a Waffle-era video is built with no tool to make one" do
    for tool <- ["ffmpeg", "ffmpegthumbnailer", Image.Video],
        do: Process.put([:bonfire_files, :choose_executable, tool], false)

    {_creator, media, name, dir} = waffle_era_media(VideoUploader, "mp4")
    File.write!(Path.join(dir, "#{name}.jpg"), "x")

    assert Files.remote_url(VideoUploader, media, :thumbnail) == "/#{dir}/#{name}.jpg"
  end

  # the version of these two is a file of its own, with a frozen extension
  if System.find_executable("pdftocairo") || System.find_executable("vips") do
    test "the thumbnail URL of a Waffle-era document is its .png" do
      {_creator, media, name, dir} = waffle_era_media(DocumentUploader, "pdf")
      File.write!(Path.join(dir, "#{name}.png"), "x")

      assert Files.remote_url(DocumentUploader, media, :thumbnail) == "/#{dir}/#{name}.png"
    end

    test "delete_files removes the thumbnail of a Waffle-era document" do
      {creator, media, name, dir} = waffle_era_media(DocumentUploader, "pdf")
      file = Path.join(dir, "#{name}.png")
      File.write!(file, "x")

      result = Files.delete_files(DocumentUploader, media, current_user: creator)

      refute File.exists?(file), "delete_files returned #{inspect(result)}"
    end
  end

  if System.find_executable("ffmpeg") do
    test "the thumbnail URL of a Waffle-era video is its .jpg" do
      {_creator, media, name, dir} = waffle_era_media(VideoUploader, "mp4")
      File.write!(Path.join(dir, "#{name}.jpg"), "x")

      assert Files.remote_url(VideoUploader, media, :thumbnail) == "/#{dir}/#{name}.jpg"
    end

    test "delete_files removes the thumbnail of a Waffle-era video" do
      {creator, media, name, dir} = waffle_era_media(VideoUploader, "mp4")
      file = Path.join(dir, "#{name}.jpg")
      File.write!(file, "x")

      result = Files.delete_files(VideoUploader, media, current_user: creator)

      refute File.exists?(file), "delete_files returned #{inspect(result)}"
    end
  end
end
