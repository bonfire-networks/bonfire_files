# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.SizeSettingsTest do
  @moduledoc """
  The upload size limits and the resize sizes are instance settings declared where the definitions read them, so the generated "Files & media" page lists them, and a value stored at instance scope is the one the definitions use.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Common.Config
  alias Bonfire.Common.ConfigSettingsRegistry
  alias Bonfire.Common.Settings
  alias Bonfire.Common.Settings.LoadInstanceConfig
  alias Bonfire.Files.BannerUploader
  alias Bonfire.Files.DocumentUploader
  alias Bonfire.Files.EmojiUploader
  alias Bonfire.Files.IconUploader
  alias Bonfire.Files.ImageUploader
  alias Bonfire.Files.InstanceIconUploader
  alias Bonfire.Files.VideoUploader

  # {key as read, a value to store, what reads it}
  @keys [
    {[:bonfire_files, :max_upload_size], 7, &DocumentUploader.max_file_size/0, 7_000_000},
    {[:bonfire_files, :max_user_video_file_size], 9, &VideoUploader.max_file_size/0, 9_000_000},
    {[:bonfire_files, :max_image_megapixels], 12, nil, nil},
    {[ImageUploader, :max_width], 333, &ImageUploader.max_width/0, 333},
    {[ImageUploader, :max_height], 444, &ImageUploader.max_height/0, 444},
    {[Bonfire.Files, :max_sizes, :banner, :width], 1234, &BannerUploader.max_width/0, 1234},
    {[Bonfire.Files, :max_sizes, :banner, :height], 432, &BannerUploader.max_height/0, 432},
    {[Bonfire.Files, :max_sizes, :video, :width], 321, &VideoUploader.max_width/0, 321},
    {[Bonfire.Files, :max_sizes, :video, :height], 123, &VideoUploader.max_height/0, 123},
    {[Bonfire.Files, :max_sizes, :icon, :size], 99, &IconUploader.max_size/0, 99},
    {[Bonfire.Files, :max_sizes, :instance_icon, :size], 256, &InstanceIconUploader.max_size/0,
     256},
    {[EmojiUploader, :max_size], 64, &EmojiUploader.max_size/0, 64}
  ]

  setup do
    all_keys =
      Enum.map(@keys, &elem(&1, 0)) ++
        [[:bonfire_files, :max_user_images_file_size]]

    originals = for keys <- all_keys, do: {keys, Config.get(keys)}

    on_exit(fn ->
      for {keys, original} <- originals do
        if is_nil(original), do: unset(keys), else: Config.put(keys, original)
      end
    end)
  end

  # the upload limits and the image sizes are each a subcategory of the media page
  @upload_limits [
    [:bonfire_files, :max_upload_size],
    [:bonfire_files, :max_user_video_file_size],
    [:bonfire_files, :max_image_megapixels]
  ]

  describe "declared settings" do
    test "upload limits and image sizes are subcategories of the media page" do
      tree = ConfigSettingsRegistry.category_tree()

      assert tree[:upload_limits][:parent] == :media
      assert tree[:image_sizes][:parent] == :media
      assert is_binary(ConfigSettingsRegistry.category(:upload_limits)[:name])
      assert is_binary(ConfigSettingsRegistry.category(:image_sizes)[:name])

      assert ConfigSettingsRegistry.declaration(
               Config.keys_tree([:bonfire_files, :max_user_images_file_size])
             )[:category] == :upload_limits
    end

    for {keys, _value, _reader, _expected} <- @keys do
      test "#{inspect(keys)} is an instance integer setting of the media page" do
        declaration = ConfigSettingsRegistry.declaration(Config.keys_tree(unquote(keys)))

        assert [_ | _] = declaration

        assert declaration[:category] ==
                 if(unquote(keys) in @upload_limits, do: :upload_limits, else: :image_sizes)

        assert declaration[:scopes] == [:instance]
        assert declaration[:type] == :integer
        assert declaration[:min] == 1
        assert is_binary(declaration[:name]) and declaration[:name] != ""
      end
    end
  end

  describe "stored at instance scope" do
    for {keys, value, reader, expected} <- @keys do
      test "#{inspect(keys)} is read back" do
        assert {:ok, _} =
                 Settings.put(unquote(keys), unquote(value),
                   scope: :instance,
                   skip_boundary_check: true
                 )

        assert Config.get(unquote(keys)) == unquote(value)

        if reader = unquote(reader) do
          assert reader.() == unquote(expected)
        end
      end
    end

    test "a size below the minimum is refused" do
      assert {:error, _} =
               Settings.put([Bonfire.Files, :max_sizes, :banner, :width], 0,
                 scope: :instance,
                 skip_boundary_check: true
               )
    end
  end

  # `default_from_env:` is the baseline: nothing in Config (the runtime config no longer fills these keys), so the variable is read, cast to the declared type; `LoadInstanceConfig` (after the runtime config, see `Bonfire.Application`) writes the saved instance settings into Config over it
  # {keys, env var, reader, default read when the env gives nothing, factor of the reader}
  @env_keys [
    {[:bonfire_files, :max_upload_size], "UPLOAD_LIMIT", &DocumentUploader.max_file_size/0, 20,
     1_000_000},
    {[:bonfire_files, :max_user_images_file_size], "UPLOAD_LIMIT_IMAGES",
     &ImageUploader.max_file_size/0, 5, 1_000_000},
    {[:bonfire_files, :max_user_video_file_size], "UPLOAD_LIMIT_VIDEOS",
     &VideoUploader.max_file_size/0, 20, 1_000_000},
    {[ImageUploader, :max_width], "IMAGE_MAX_W", &ImageUploader.max_width/0, 700, 1},
    {[ImageUploader, :max_height], "IMAGE_MAX_H", &ImageUploader.max_height/0, 700, 1}
  ]

  defp unset(keys) do
    [app | rest] = Config.keys_tree(keys)
    if not is_nil(Config.get(keys)), do: Config.delete(rest, app)
  end

  # what `Bonfire.Application` does at boot: the variables are put in Config where it has nothing for the key
  defp boot(keys) do
    unset(keys)
    LoadInstanceConfig.load_config()
  end

  defp with_env(var, value) do
    original = System.get_env(var)

    on_exit(fn ->
      if original, do: System.put_env(var, original), else: System.delete_env(var)
    end)

    if value, do: System.put_env(var, value), else: System.delete_env(var)
  end

  describe "the env var as the default" do
    for {keys, var, reader, default, factor} <- @env_keys do
      test "#{var}: used with nothing saved, a bad value gives the default, a saved one wins" do
        keys = unquote(keys)
        var = unquote(var)
        reader = unquote(reader)
        default = unquote(default)
        factor = unquote(factor)

        on_exit(fn -> unset(keys) end)

        # unset: the code's default
        with_env(var, nil)
        boot(keys)
        assert reader.() == default * factor

        # set: cast to an integer
        System.put_env(var, "13")
        boot(keys)
        assert reader.() == 13 * factor

        # not a number, or below the declared minimum: the code's default
        System.put_env(var, "lots")
        boot(keys)
        assert reader.() == default * factor
        System.put_env(var, "0")
        boot(keys)
        assert reader.() == default * factor

        # a value in Config (set by the config files or the runtime config) is kept
        System.put_env(var, "13")
        Config.put(keys, 41)
        LoadInstanceConfig.load_config()
        assert reader.() == 41 * factor

        assert {:ok, _} = Settings.put(keys, 55, scope: :instance, skip_boundary_check: true)
        assert reader.() == 55 * factor
      end
    end

    # the key is declared where `ImageUploader` reads it; these only read what is in Config
    for reader <- [
          &BannerUploader.max_file_size/0,
          &IconUploader.max_file_size/0,
          &InstanceIconUploader.max_file_size/0,
          &EmojiUploader.max_file_size/0,
          &Bonfire.Files.FaviconStore.max_file_size/0
        ] do
      test "#{inspect(reader)} reads the image limit from Config, not from the variable" do
        reader = unquote(reader)
        keys = [:bonfire_files, :max_user_images_file_size]

        unset(keys)
        on_exit(fn -> unset(keys) end)
        with_env("UPLOAD_LIMIT_IMAGES", nil)
        before = reader.()

        System.put_env("UPLOAD_LIMIT_IMAGES", "13")
        assert reader.() == before

        # after boot it is in Config
        LoadInstanceConfig.load_config()
        assert reader.() != before
      end
    end

    test "UPLOAD_LIMIT_IMAGE_MEGAPIXELS caps the pixels an image may declare" do
      # restored by `setup`: putting back a `nil` original would leave the key set to `nil`, which `Config.get/2` returns over the code's default
      keys = [:bonfire_files, :max_image_megapixels]
      unset(keys)

      path = Path.join(System.tmp_dir!(), "huge_#{System.unique_integer([:positive])}.png")
      File.write!(path, Bonfire.Files.TestImages.huge_png())
      on_exit(fn -> File.rm(path) end)
      file_info = %{media_type: "image/png"}

      # 900 million pixels: over the default of 100
      with_env("UPLOAD_LIMIT_IMAGE_MEGAPIXELS", nil)
      boot(keys)
      assert {:error, _} = Bonfire.Files.check_pixel_cap(file_info, path)

      System.put_env("UPLOAD_LIMIT_IMAGE_MEGAPIXELS", "1000")
      boot(keys)
      assert :ok = Bonfire.Files.check_pixel_cap(file_info, path)

      System.put_env("UPLOAD_LIMIT_IMAGE_MEGAPIXELS", "many")
      boot(keys)
      assert {:error, _} = Bonfire.Files.check_pixel_cap(file_info, path)

      # saved over the env
      System.put_env("UPLOAD_LIMIT_IMAGE_MEGAPIXELS", "1000")
      boot(keys)
      Config.put(keys, 10)
      assert {:error, _} = Bonfire.Files.check_pixel_cap(file_info, path)
    end
  end
end
