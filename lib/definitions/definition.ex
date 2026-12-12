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

      # the stored versions besides the default: the thumbnail (a bare id, as always) and any other (a map, see `Bonfire.Files.Definition.store_extra_versions/4`), then what the definition adds of its own
      def build_metadata(
            %Bonfire.Files.Versions{files: %{default: %{}} = files} = upload,
            storage,
            opts
          )
          when map_size(files) > 1 do
        with {:ok, stored} <-
               Bonfire.Files.Definition.store_extra_versions(__MODULE__, upload, storage, opts) do
          Map.merge(own_metadata(upload), stored)
        end
      end

      # decided when the using module compiles, so other uploaders don't get a clause whose guard can never match
      if __MODULE__ in [
           Bonfire.Files.ImageUploader,
           Bonfire.Files.BannerUploader,
           Bonfire.Files.IconUploader,
           Bonfire.Files.InstanceIconUploader
         ] do
        # the image uploaders read the blurhash and size of the default file (a bare `%{default: %{path: path}}` too)
        def build_metadata(%{} = upload, _storage, _opts), do: own_metadata(upload)

        defp own_metadata(%{files: %{default: %{path: path}}}) when is_binary(path),
          do: image_metadata(path)

        defp own_metadata(%{default: %{path: path}}) when is_binary(path),
          do: image_metadata(path)

        defp own_metadata(_upload), do: %{}

        defp image_metadata(path) do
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
      else
        defp own_metadata(_upload), do: %{}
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

  @doc "The short name of a definition, used in the name of the files and keys of its versions: the module's last part without `Uploader`, underscored (`Bonfire.Files.IconUploader` gives `\"icon\"`), or `nil` for an atom that is not a module."
  def short_name(module) when is_atom(module) do
    if String.starts_with?(Atom.to_string(module), "Elixir."), do: do_short_name(module)
  end

  defp do_short_name(module) do
    module
    |> Module.split()
    |> List.last()
    |> String.replace_suffix("Uploader", "")
    |> Macro.underscore()
  end

  @doc """
  Stores the versions of an upload besides its default one, with the definition's own `store/3`, and gives what goes in the locator's metadata (or the error of the first store that failed):
  - the thumbnail is stored under the name it has, and its key holds a bare id
  - any other version is stored as `<name of the default file without extension>.<definition>-<version><its extension>`, and its key holds a map with the `id`, `width`, `height`, `size` and `mediaType` of the stored file
  """
  def store_extra_versions(module, %Bonfire.Files.Versions{files: files} = upload, storage, opts) do
    base = upload |> Entrepot.Upload.name() |> Path.rootname()

    files
    |> Enum.reject(fn {version, _} -> version == :default end)
    |> Enum.sort()
    |> Enum.reduce_while({:ok, %{}}, fn
      # the same file as the default one: not stored twice, its id is the default's (see `resolve_same_as_default/1`)
      {version, %{same_as: :default, path: path}}, {:ok, stored} ->
        {:cont,
         {:ok,
          Map.put(
            stored,
            key(version),
            Map.put(value(version, nil, %{path: path}), "same_as", "default")
          )}}

      {version, file}, {:ok, stored} ->
        store_opts =
          if version == :thumbnail,
            do: opts,
            else: Keyword.put(opts, :name, version_file_name(base, module, version, file))

        case module.store(%Bonfire.Files.Versions{files: %{version => file}}, storage, store_opts) do
          {:ok, %{id: id}} ->
            {:cont, {:ok, Map.put(stored, key(version), value(version, id, file))}}

          error ->
            {:halt, error}
        end
    end)
  end

  defp key(:thumbnail), do: :thumbnail
  defp key(version), do: to_string(version)

  defp value(:thumbnail, id, _file), do: id

  defp value(_version, id, %{path: path}), do: version_value(id, path)

  @doc "What the locator's metadata holds of a stored version: its `id`, and the `width`, `height`, `size` and `mediaType` read from the file at `path`."
  def version_value(id, path) do
    {width, height} =
      case Bonfire.Files.MediaEdit.dimensions(path) do
        {_, _} = size -> size
        _ -> {nil, nil}
      end

    {:ok, info} = Bonfire.Files.extract_metadata(path)

    %{
      "id" => id,
      "width" => width,
      "height" => height,
      "size" => info.size,
      "mediaType" => info.media_type
    }
  end

  @doc "Gives a version that is the default file (`\"same_as\" => \"default\"`, made when the upload's `max` is the file stored as the default) the id of the stored default file."
  def resolve_same_as_default(%Entrepot.Locator{id: id, metadata: %{} = metadata} = locator) do
    metadata =
      Map.new(metadata, fn
        {key, %{"same_as" => "default"} = version} ->
          {key, version |> Map.delete("same_as") |> Map.put("id", id)}

        other ->
          other
      end)

    %{locator | metadata: metadata}
  end

  def resolve_same_as_default(other), do: other

  defp version_file_name(base, _module, :max, %{filename: filename}),
    do: "#{base}.max#{Path.extname(filename)}"

  defp version_file_name(base, module, version, %{filename: filename}),
    do: "#{base}.#{short_name(module)}-#{version}#{Path.extname(filename)}"

  defmacro __before_compile__(_env) do
    quote do
      def versions, do: @versions

      # after the uploader's own clauses, so a version or file it has no clause for is left as it is
      def transform(_version, _file), do: :noaction
    end
  end
end
