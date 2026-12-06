defmodule Bonfire.Files.LegacyWaffleHelpers do
  @moduledoc """
  What the migration of Waffle-era media (a `path` that isn't a URL, no `file`) needs: which uploader stored a row, and the `%Entrepot.Locator{}` of its file. Used by `Bonfire.Files.DataMigrations.MigrateWaffleEraFiles`.
  """

  use Bonfire.Common.Config
  import Untangle
  import Bonfire.Common.Config, only: [repo: 0]

  alias Bonfire.Files
  alias Bonfire.Files.Media
  alias Bonfire.Common
  alias Common.Types

  @doc "The `%Entrepot.Locator{}` of a file Waffle stored for `media` (a `path` and no `file`): `storage_dir`, the name, and the extension that version's file had. Nil for a remote `path` or a version the `definition` doesn't have."
  def legacy_locator(media, definition, version \\ :default)

  def legacy_locator(media, definition, nil), do: legacy_locator(media, definition, :default)

  def legacy_locator(%{path: "http" <> _}, _definition, _version), do: nil

  def legacy_locator(%{path: path} = media, definition, version) when is_binary(path) do
    # known versions come from the definition, as when the file was stored
    with true <- version in definition.versions(),
         ext when is_binary(ext) <- legacy_extension(definition, version, path) do
      dir = definition.storage_dir(version, {nil, %{creator_id: Map.get(media, :creator_id)}})

      %Entrepot.Locator{
        id: Path.join(dir, Path.basename(path, Path.extname(path)) <> "." <> ext),
        storage: Bonfire.Files.CapsuleIntegration.Attacher.storages(nil, definition)[:store]
      }
    else
      _ -> nil
    end
  end

  def legacy_locator(_media, _definition, _version), do: nil

  @doc "The URL of a Waffle-era `media` (a `path` and no `file`) for `version`, or nil."
  def url(module, %{} = media, version, opts) do
    debug(
      module,
      "Media not stored with entrepot, fallback to the locator Waffle would have used"
    )

    case legacy_locator(media, module, version) do
      %Entrepot.Locator{} = locator -> Files.maybe_cached_entrepot_url(locator, :default, opts)
      _ -> nil
    end
  end

  @doc "The local path of a Waffle-era `media` for `version`, or nil."
  def local_path(module, %{} = media, version) do
    case legacy_locator(media, module, version) do
      # the locator is already that version's file, so it is read as the default
      %Entrepot.Locator{} = locator -> Files.local_path(nil, locator, :default)
      _ -> nil
    end
  end

  @doc "Deletes every version's file of a Waffle-era `media`."
  def delete_files(module, %{} = media, opts) do
    for version <- module.versions(),
        %Entrepot.Locator{} = locator <- [legacy_locator(media, module, version)] do
      # a version that was never stored is not an error, as with Waffle
      Files.entrepot_storage_apply(:delete, locator, Bonfire.Common.Opts.to_options(opts))
    end

    :ok
  end

  # the extension each version's file had under Waffle, frozen so the id doesn't depend on the tools installed now
  defp legacy_extension(Bonfire.Files.DocumentUploader, :thumbnail, _path), do: "png"
  defp legacy_extension(Bonfire.Files.VideoUploader, :thumbnail, _path), do: "jpg"

  defp legacy_extension(_definition, :default, path),
    do: path |> Path.extname() |> String.trim_leading(".")

  defp legacy_extension(_definition, _version, _path), do: nil

  # the uploaders that wrote a Waffle-era file, by the `prefix_dir` folder the file is in
  defp folders do
    Map.new(
      [
        Bonfire.Files.ImageUploader,
        Bonfire.Files.IconUploader,
        Bonfire.Files.BannerUploader,
        Bonfire.Files.DocumentUploader,
        Bonfire.Files.VideoUploader,
        Bonfire.Files.EmojiUploader,
        Bonfire.Files.InstanceIconUploader
      ],
      &{&1.prefix_dir(), &1}
    )
  end

  @doc """
  Places the Waffle-era `rows` (maps with `id`, `path`, `creator_id`, `media_type` and `metadata`): the uploader of each, from `metadata["module"]`, else from what references it, else from the folder its file is in (the first that names one). Returns `%{id => {definition, placement}}`, with no entry for a row nothing places (logged), where `placement` is `:known` (named by `module` or by a reference, so its file isn't known to exist) or `{:folder, thumbnail_listed?}` (its file was listed).

  Costs, per batch: one query per reference kind, and for the rows left a storage listing per creator (S3: one request per 1,000 keys of that creator's folder, until its rows are found).
  """
  def place_rows(rows) do
    {by_module, rest} =
      Enum.split_with(rows, fn row ->
        definition = Files.media_module(row)

        not is_nil(definition) and Code.ensure_loaded?(definition) and
          function_exported?(definition, :versions, 0)
      end)

    placed = Map.new(by_module, &{&1.id, {Files.media_module(&1), :known}})

    references = reference_sets(rest)

    {by_reference, to_list} =
      Enum.reduce(rest, {%{}, []}, fn row, {placed, to_list} ->
        case candidates(Map.get(references, row.id, [])) do
          {:placed, definition} -> {Map.put(placed, row.id, {definition, :known}), to_list}
          {:folder, restriction} -> {placed, [{row, restriction} | to_list]}
        end
      end)

    by_folder = folder_lookup(to_list)

    for {row, _} <- to_list, !Map.has_key?(by_folder, row.id) do
      warn(row.id, "No uploader found for this Waffle-era media, leaving it as it is")
    end

    placed |> Map.merge(by_reference) |> Map.merge(by_folder)
  end

  # `%{id => [set of uploaders each reference names]}`: a reference names one uploader, or a set (a profile's `image_id` holds banners and images)
  defp reference_sets(rows) do
    import Ecto.Query
    ids = Enum.map(rows, & &1.id)

    configured =
      for {schema, fields} <- Config.get([Media, :uploader_by_reference], []),
          # an extension that isn't enabled has no such column
          Code.ensure_loaded?(schema) and function_exported?(schema, :__schema__, 1),
          {field, uploaders} <- fields,
          media_id <-
            repo().all(
              from(r in schema, where: field(r, ^field) in ^ids, select: field(r, ^field))
            ) do
        {media_id, List.wrap(uploaders)}
      end

    attached = repo().all(from(f in Files, where: f.media_id in ^ids, select: {f.media_id, f.id}))

    emoji_ids = emoji_ids(Enum.map(attached, &elem(&1, 1)))
    types = Map.new(rows, &{&1.id, &1.media_type})

    attachments =
      for {media_id, object_id} <- attached,
          uploader =
            if(MapSet.member?(emoji_ids, object_id),
              do: Bonfire.Files.EmojiUploader,
              else: Files.definition_module(nil, %{media_type: types[media_id]})
            ),
          is_atom(uploader) and not is_nil(uploader) do
        {media_id, [uploader]}
      end

    emoji_typed =
      for %{media_type: "emoji", id: id} <- rows, do: {id, [Bonfire.Files.EmojiUploader]}

    (configured ++ attachments ++ emoji_typed)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp emoji_ids([]), do: MapSet.new()

  defp emoji_ids(object_ids) do
    import Ecto.Query

    with emoji when not is_nil(emoji) <- Common.Extend.maybe_module(Bonfire.Data.Social.Emoji),
         table_id when is_binary(table_id) <- Types.table_id(emoji) do
      from(p in Needle.Pointer,
        where: p.id in ^object_ids and p.table_id == ^table_id,
        select: p.id
      )
      |> repo().all()
      |> MapSet.new()
    else
      _ -> MapSet.new()
    end
  end

  # what the references say: all agreeing on one uploader places the row; a set (or none) sends it to the folder, which only accepts a set's uploaders; references that disagree leave the folder to decide alone
  defp candidates([]), do: {:folder, nil}

  defp candidates(sets) do
    case Enum.reduce(sets, fn set, common -> Enum.filter(common, &(&1 in set)) end) do
      [one] -> {:placed, one}
      [] -> {:folder, nil}
      many -> {:folder, many}
    end
  end

  # one listing of each creator's folder per batch: the file a row's `path` names is in `data/uploads/<creator_id>/<prefix_dir>/`
  defp folder_lookup([]), do: %{}

  defp folder_lookup(to_list) do
    storage =
      Bonfire.Files.CapsuleIntegration.Attacher.storages(nil, Bonfire.Files.ImageUploader)[:store]

    folders = folders()

    to_list
    |> Enum.group_by(fn {row, _} -> row.creator_id end)
    |> Enum.flat_map(fn {creator_id, entries} ->
      dir = "data/uploads/#{creator_id}"
      paths = MapSet.new(entries, fn {row, _} -> row.path end)

      # keys come in order: once a key sorts past every found `<name>.<ext>`, the version file next to each (`<name>.png`) is listed if it exists
      done? = fn ids ->
        found = Enum.filter(ids, &(Path.basename(&1) in paths))

        MapSet.subset?(paths, MapSet.new(found, &Path.basename/1)) and
          List.last(ids) > Enum.max(Enum.map(found, &(Path.rootname(&1) <> ".~")))
      end

      ids =
        case storage.list(dir <> "/", until: done?) do
          {:ok, ids} ->
            ids

          {:error, error} ->
            raise "Could not list #{dir} to find Waffle-era files: #{inspect(error)}"
        end

      listed = MapSet.new(ids)
      by_path = Enum.group_by(ids, &Path.basename/1)

      for {row, restriction} <- entries,
          {definition, thumbnail?} <- [
            folder_match(row, restriction, dir, by_path, folders, listed)
          ] do
        {row.id, {definition, {:folder, thumbnail?}}}
      end
    end)
    |> Map.new()
  end

  # the one folder holding the row's file (two folders is a doubt, not a match), if it names an uploader the references accept
  defp folder_match(row, restriction, dir, by_path, folders, listed) do
    case for(
           id <- Map.get(by_path, row.path, []),
           Path.dirname(Path.dirname(id)) == dir,
           do: Path.basename(Path.dirname(id))
         ) do
      [folder] ->
        definition = folders[folder]

        if definition && (is_nil(restriction) or definition in restriction) do
          thumbnail = legacy_locator(row, definition, :thumbnail)
          {definition, !!(thumbnail && MapSet.member?(listed, thumbnail.id))}
        end

      [] ->
        nil

      many ->
        warn(many, "Waffle-era media #{row.id} has its file in several folders")
        nil
    end
  end

  @doc """
  The `%Entrepot.Locator{}` to store for a Waffle-era `row` placed with `definition` (see `place_rows/1`): its `:default` file, with the `:thumbnail` file's id in `metadata` where the uploader has that version and the file exists.

  A row placed by `:known` is checked on Disk (the `:default` file must exist, the `:thumbnail` is left out if missing), and not on S3, which has no cheap check (a missing file then has a locator to nothing, as its compat URL points at nothing). A row found in a folder was listed already. `{:error, :not_found}` when the `:default` file is missing. A storage error raises.
  """
  def locator(row, definition, placement) do
    storage = Bonfire.Files.CapsuleIntegration.Attacher.storages(nil, definition)[:store]
    default = legacy_locator(row, definition, :default)
    thumbnail = legacy_locator(row, definition, :thumbnail)

    thumbnail_id =
      case {placement, storage} do
        {{:folder, listed?}, _} ->
          listed? && thumbnail && thumbnail.id

        {:known, Entrepot.Storages.Disk} ->
          thumbnail && storage.exists?(thumbnail.id) && thumbnail.id

        # no check on S3
        {:known, _} ->
          thumbnail && thumbnail.id
      end

    cond do
      is_nil(default) ->
        {:error, :not_found}

      placement == :known and storage == Entrepot.Storages.Disk and !storage.exists?(default.id) ->
        {:error, :not_found}

      true ->
        {:ok, %{default | metadata: if(thumbnail_id, do: %{thumbnail: thumbnail_id}, else: %{})}}
    end
  end
end
