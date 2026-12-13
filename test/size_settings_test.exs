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

      # the image upload limit is the serving size times a ratio, in the same category (the old limit setting is no longer declared)
      assert ConfigSettingsRegistry.declaration(
               Config.keys_tree([:bonfire_files, :max_image_serving_size])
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

  describe "the image upload limit from the serving size" do
    @serving [:bonfire_files, :max_image_serving_size]
    @ratio [:bonfire_files, :image_upload_ratio]
    @keep_except_location [:bonfire_files, :keep_image_metadata_except_location]
    @strip_author [:bonfire_files, :strip_author_metadata]
    @old [:bonfire_files, :max_user_images_file_size]
    @image_readers [
      &ImageUploader.max_file_size/0,
      &BannerUploader.max_file_size/0,
      &IconUploader.max_file_size/0,
      &InstanceIconUploader.max_file_size/0
    ]

    setup do
      keys = [@serving, @ratio, @keep_except_location, @strip_author, @old]
      originals = for k <- keys, do: {k, Config.get(k)}

      on_exit(fn ->
        for {k, original} <- originals do
          unset(k)
          if not is_nil(original), do: Config.put(k, original)
        end
      end)

      for k <- keys, do: unset(k)
      with_env("UPLOAD_LIMIT_IMAGES", nil)
      with_env("STRIP_IMAGE_AUTHOR_METADATA", nil)
      :ok
    end

    test "the serving size, the ratio, the metadata toggle and the author toggle are declared as instance settings of the upload limits" do
      for {keys, type} <- [
            {@serving, :float},
            {@ratio, :integer},
            {@keep_except_location, :boolean},
            {@strip_author, :boolean}
          ] do
        declaration = ConfigSettingsRegistry.declaration(Config.keys_tree(keys))

        assert [_ | _] = declaration, "#{inspect(keys)} is not declared"
        assert declaration[:category] == :upload_limits
        assert declaration[:scopes] == [:instance]
        assert declaration[:type] == type
        assert is_binary(declaration[:name]) and declaration[:name] != ""
      end
    end

    test "the two metadata toggles are shown as radios, with a label for each choice" do
      for keys <- [@keep_except_location, @strip_author] do
        declaration = ConfigSettingsRegistry.declaration(Config.keys_tree(keys))

        assert declaration[:widget] == :radios, "#{inspect(keys)} is not radios"

        for value <- [false, true] do
          label = declaration[:labels][value]
          assert is_binary(label) and label != "", "#{inspect(keys)} has no label for #{value}"
        end
      end
    end

    test "the file sizes in MB have the unit `MB`, which is not in their names" do
      for keys <- [
            @serving,
            [:bonfire_files, :max_upload_size],
            [:bonfire_files, :max_user_video_file_size]
          ] do
        declaration = ConfigSettingsRegistry.declaration(Config.keys_tree(keys))

        assert declaration[:unit] == "MB", "#{inspect(keys)} has no unit"
        refute declaration[:name] =~ "MB", "#{inspect(keys)} has the unit in its name"
      end
    end

    test "the image sizes have the unit `pixels`, and the pixel cap `megapixels`, which are not in their names" do
      for {keys, _value, _reader, _expected} <- @keys,
          keys not in [
            [:bonfire_files, :max_upload_size],
            [:bonfire_files, :max_user_video_file_size]
          ] do
        unit =
          if keys == [:bonfire_files, :max_image_megapixels], do: "megapixels", else: "pixels"

        declaration = ConfigSettingsRegistry.declaration(Config.keys_tree(keys))

        assert declaration[:unit] == unit, "#{inspect(keys)} has no unit #{unit}"
        refute declaration[:name] =~ "pixels", "#{inspect(keys)} has the unit in its name"
      end
    end

    test "the page shows the defaults of the serving size (0.5), the ratio (20) and the two toggles (off)" do
      defaults =
        for {keys, declaration, _access} <-
              ConfigSettingsRegistry.in_category(:upload_limits, :instance,
                skip_boundary_check: true
              ),
            into: %{},
            do: {keys, declaration[:default]}

      assert defaults[@serving] == 0.5
      assert defaults[@ratio] == 20
      assert defaults[@keep_except_location] == false
      assert defaults[@strip_author] == false
    end

    test "with nothing set, any metadata left means a re-encode, and the author tags are kept" do
      assert Bonfire.Files.ServingSize.metadata_check() == :any
      assert Bonfire.Files.MediaEdit.strip_author_metadata?() == false
    end

    test "stored at instance scope, the four settings are what the definitions use" do
      for {keys, value} <- [
            {@serving, 2.0},
            {@ratio, 3},
            {@keep_except_location, true},
            {@strip_author, true}
          ] do
        assert {:ok, _} = Settings.put(keys, value, scope: :instance, skip_boundary_check: true)
        assert Config.get(keys) == value
      end

      for reader <- @image_readers, do: assert(reader.() == 6_000_000)
      assert Bonfire.Files.ServingSize.upload_ratio() == 3
      assert Bonfire.Files.ServingSize.metadata_check() == :location
      assert Bonfire.Files.MediaEdit.strip_author_metadata?() == true
    end

    test "STRIP_IMAGE_AUTHOR_METADATA turns the author toggle on when nothing is saved, and a saved value wins" do
      on_exit(fn -> unset(@strip_author) end)

      System.put_env("STRIP_IMAGE_AUTHOR_METADATA", "1")
      boot(@strip_author)
      assert Bonfire.Files.MediaEdit.strip_author_metadata?() == true

      System.put_env("STRIP_IMAGE_AUTHOR_METADATA", "0")
      boot(@strip_author)
      assert Bonfire.Files.MediaEdit.strip_author_metadata?() == false

      System.put_env("STRIP_IMAGE_AUTHOR_METADATA", "1")

      assert {:ok, _} =
               Settings.put(@strip_author, false, scope: :instance, skip_boundary_check: true)

      assert Bonfire.Files.MediaEdit.strip_author_metadata?() == false
    end

    test "a serving size or a ratio below the minimum is refused" do
      for {keys, value} <- [{@serving, 0.0}, {@ratio, 0}] do
        assert {:error, _} =
                 Settings.put(keys, value, scope: :instance, skip_boundary_check: true),
               "#{inspect(keys)} took #{inspect(value)}"
      end
    end

    test "the old limit is no longer a setting of the page: it is not declared" do
      assert nil == ConfigSettingsRegistry.declaration(Config.keys_tree(@old))
    end

    test "nothing set: 10 MB, for every image definition (serving size 0.5 MB times ratio 20)" do
      for reader <- @image_readers, do: assert(reader.() == 10_000_000)
    end

    test "serving size 2 and ratio 3: 6 MB" do
      Config.put(@serving, 2)
      Config.put(@ratio, 3)

      for reader <- @image_readers, do: assert(reader.() == 6_000_000)
    end

    test "only the ratio set: the default serving size times it" do
      Config.put(@ratio, 4)

      for reader <- @image_readers, do: assert(reader.() == 2_000_000)
    end

    test "a value stored under the old key is not read: the default 10 MB" do
      Config.put(@old, 8)

      for reader <- @image_readers, do: assert(reader.() == 10_000_000)
    end

    test "the env var UPLOAD_LIMIT_IMAGES sets the limit when no serving size is set, and the serving size is the limit over the ratio" do
      with_env("UPLOAD_LIMIT_IMAGES", "8")
      # as at boot: the old key is not declared, so nothing loads the variable into Config
      LoadInstanceConfig.load_config()

      for reader <- @image_readers, do: assert(reader.() == 8_000_000)
      assert Bonfire.Files.ServingSize.serving_size() == 400_000

      Config.put(@ratio, 4)

      for reader <- @image_readers, do: assert(reader.() == 8_000_000)
      assert Bonfire.Files.ServingSize.serving_size() == 2_000_000
    end

    test "a bad env var (not a number, or zero) gives the default" do
      for bad <- ["lots", "0", ""] do
        with_env("UPLOAD_LIMIT_IMAGES", bad)
        for reader <- @image_readers, do: assert(reader.() == 10_000_000)
      end
    end

    test "a serving size set wins over the env var: serving size times ratio" do
      with_env("UPLOAD_LIMIT_IMAGES", "8")
      Config.put(@serving, 2)

      for reader <- @image_readers, do: assert(reader.() == 40_000_000)

      Config.put(@ratio, 3)

      for reader <- @image_readers, do: assert(reader.() == 6_000_000)
    end

    # a custom emoji is small, and the favicon and the auth background are shown at their stored size: they have their own limits, which the old key no longer sets
    @own_limits [
      {&Bonfire.Files.EmojiUploader.max_file_size/0, 200_000},
      {&Bonfire.Files.FaviconStore.max_file_size/0, 500_000},
      {&Bonfire.UI.Me.AuthBackgroundUploader.max_file_size/0, 500_000}
    ]

    test "Emoji (0.2 MB), the favicon (0.5 MB) and the auth background (0.5 MB) have their own limits" do
      for {reader, bytes} <- @own_limits, do: assert(reader.() == bytes)
    end

    test "those limits ignore the old key, even when it is stored" do
      Config.put(@old, 8)
      for {reader, bytes} <- @own_limits, do: assert(reader.() == bytes)
    end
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

    test "UPLOAD_LIMIT_IMAGES does not change the limits of Emoji, the favicon or the auth background" do
      with_env("UPLOAD_LIMIT_IMAGES", "13")
      LoadInstanceConfig.load_config()
      for {reader, bytes} <- @own_limits, do: assert(reader.() == bytes)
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
