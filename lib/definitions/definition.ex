# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.Definition do
  @moduledoc """
  Base for the uploaders: checks media types parsed through magic bytes instead of file extensions, which can be modified by the user.

  It defines `versions/0` (from `@versions`, `[:default]` unless the uploader sets it), a catch-all `transform/2` returning `:noaction` after the uploader's own clauses, `async/0` and `filename/2`.
  """

  @callback allowed_media_types() :: [binary] | :all
  @callback max_file_size() :: [integer] | :all

  defmacro __using__(_opts) do
    quote do
      @behaviour Bonfire.Files.Definition

      # TODO: remove, once nothing needs the Waffle callbacks (the compat paths use `LegacyWaffleHelpers.legacy_locator/3`)
      # use Waffle.Definition

      # the uploader's own `@versions` replaces this
      @versions [:default]
      @before_compile Bonfire.Files.Definition

      use Bonfire.Files.Prepare

      use Entrepot.Uploader,
        storages: {Bonfire.Files.CapsuleIntegration.Attacher, :storages, [__MODULE__]}

      import Untangle
      use Bonfire.Common.Config
      use Bonfire.Common.Settings
      use Bonfire.Common.Localise
      alias Bonfire.Files

      # TODO: remove, nothing reads it
      # @acl :public_read

      def async, do: true

      @doc "The `{width, height}` an upload is resized to exactly (a cover preset), or `nil` where it is only fitted within a box."
      def preset_size, do: nil

      def filename(_version, {file, _scope}),
        do: Path.basename(file.file_name, Path.extname(file.file_name))

      def upload(creator, file, attrs \\ %{}, opts \\ []) do
        Files.upload(__MODULE__, creator, file, attrs, opts)
      end

      def remote_url(media, version \\ nil, opts \\ [])

      def remote_url(media, version, opts),
        do: Files.remote_url(__MODULE__, media, version, opts)

      def permanent_url(media, version \\ nil, opts \\ [])

      def permanent_url(media, version, opts),
        do: Files.permanent_url(__MODULE__, media, version, opts) |> debug("permanent_url")

      def blurred(media), do: Files.Blurred.blurred(media, definition: __MODULE__)

      def blurhash(media), do: Files.Blurred.blurhash(media, definition: __MODULE__)

      def validate(media), do: Files.validate(media, allowed_media_types(), max_file_size())

      def storage_dir(_, {_file, %{creator_id: creator_id}}) when is_binary(creator_id) do
        "data/uploads/#{creator_id}/#{prefix_dir()}"
      end

      def storage_dir(_, {_file, _}) do
        "data/uploads/_/#{prefix_dir()}"
      end

      def build_options(upload, :cache, opts) do
        storage_dir = storage_dir(:cache, {upload, %{creator_id: "cache"}})

        Keyword.put(opts, :prefix, storage_dir)
        |> debug()
      end

      def build_options(upload, :store, opts) do
        storage_dir = storage_dir(:store, {upload, %{creator_id: opts[:creator_id]}})

        opts
        |> Keyword.put(:prefix, storage_dir)
        |> Keyword.drop([:creator_id])
        |> debug()
      end

      def build_metadata(%{thumbnail: %{} = thumbnail, default: %{}}, storage, opts) do
        with {:ok, %{id: id}} <-
               store(%Bonfire.Files.Versions{thumbnail: thumbnail}, storage, opts) do
          %{thumbnail: id}
        end
      end

      # decided when the using module compiles, so other uploaders don't get a clause whose guard can never match
      if __MODULE__ in [
           Bonfire.Files.ImageUploader,
           Bonfire.Files.BannerUploader,
           Bonfire.Files.IconUploader,
           Bonfire.Files.InstanceIconUploader
         ] do
        def build_metadata(%{default: %{path: path}}, _storage, _opts) when is_binary(path) do
          %{}
          |> then(fn meta ->
            if hash = Bonfire.Files.Blurred.make_blurhash(path),
              do: Map.put(meta, :blurhash, hash),
              else: meta
          end)
          |> then(fn meta ->
            # the size of the preset is not stored: it is where a row with none falls back to (see `Bonfire.Files.Media.metadata/1`)
            case Bonfire.Files.MediaEdit.dimensions(path) do
              {width, height} = size ->
                if size == preset_size(),
                  do: meta,
                  else: Map.merge(meta, %{width: width, height: height})

              _ ->
                meta
            end
          end)
          |> debug()
        end
      end

      def build_metadata(upload, storage, opts) do
        debug(__MODULE__)
        debug(upload)
        debug(storage)
        debug(opts)
        %{}
      end

      def attach(tuple, changeset) do
        Bonfire.Files.CapsuleIntegration.Attacher.attach(tuple, changeset, __MODULE__)
      end

      defoverridable storage_dir: 2, preset_size: 0
    end
  end

  defmacro __before_compile__(_env) do
    quote do
      def versions, do: @versions

      # after the uploader's own clauses, so a version or file it has no clause for is left as it is
      def transform(_version, _file), do: :noaction
    end
  end
end
