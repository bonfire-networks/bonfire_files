defmodule Bonfire.Files.AddedVersions do
  @moduledoc """
  Adds the versions of another definition to a Media row that already has a stored file, so one source used as an icon and as a post image is one row.

  The versions are made from the row's `max` file (see `Bonfire.Files.MaxVersion`), stored beside the others as `<media id>.<definition>-<version>.<ext>`, and listed in the locator's metadata under `<definition>:<version>` (eg. `icon:default`). Every live row that holds the same stored file gets the new keys, in one statement.
  """
  import Untangle
  import Ecto.Query
  import Bonfire.Common.Config, only: [repo: 0]
  alias Bonfire.Files
  alias Bonfire.Files.{Definition, Media, Versions}

  @doc "Whether `media` has what `definition` makes: it is the definition that made the row, or the definition's versions were added to it."
  def has_definition?(%Media{file: %Entrepot.Locator{metadata: metadata}} = media, definition) do
    Files.media_module(media) == definition or
      is_map(metadata["#{Definition.short_name(definition)}:default"])
  end

  def has_definition?(_media, _definition), do: false

  @doc "Whether the versions of a definition can be added to `media`: it holds a `max` file to make them from."
  def can_add?(%Media{file: %Entrepot.Locator{metadata: %{"max" => %{"id" => id}}}})
      when is_binary(id),
      do: true

  def can_add?(_media), do: false

  @doc """
  Adds the versions of `definition` to `media`, and gives the row with its locator updated: `{:ok, media}`. A row that has the definition already, or has no `max`, is given as it is. A definition that refuses the stored file (its type or size) gives `{:error, message}` and changes nothing.
  """
  def add(%Media{file: %Entrepot.Locator{}} = media, definition)
      when is_atom(definition) and not is_nil(definition) do
    if has_definition?(media, definition) or not can_add?(media),
      do: {:ok, media},
      else: do_add(media, definition)
  end

  def add(media, _definition), do: {:ok, media}

  defp do_add(
         %Media{file: %Entrepot.Locator{metadata: metadata} = locator} = media,
         definition
       ) do
    max = metadata["max"]

    # scope as the definition's own `prepare/1` reads it: what was stored (not what was uploaded) is what is checked
    scope = %{
      creator_id: media.creator_id,
      file_info: %{media_type: max["mediaType"], size: max["size"]},
      skip_max: true
    }

    case source(locator, max["id"]) do
      {:ok, source} ->
        result =
          with {:ok, %Versions{files: files}} <- prepare(definition, source, scope),
               {:ok, added} <- store(media, definition, source, files, max) do
            update_rows(locator, added)
            {:ok, %{media | file: %{locator | metadata: Map.merge(metadata, added)}}}
          else
            error ->
              debug(error, "could not add the versions of #{inspect(definition)}")
              normalise_error(error)
          end

        clean_temp(source)
        result

      error ->
        normalise_error(error)
    end
  end

  # the `max` file, read in place from a local storage, else downloaded to a temp file
  defp source(%Entrepot.Locator{} = locator, max_id) do
    Entrepot.Versions.variant(%{locator | id: max_id, metadata: %{}}, :noaction)
  end

  defp prepare(definition, source, scope) do
    case definition.prepare({%{path: source.path, filename: source.file_name}, scope}) do
      {:ok, %Versions{}} = ok -> ok
      {:error, _} = error -> error
      other -> {:error, other}
    end
  end

  defp store(media, definition, source, files, max) do
    short = Definition.short_name(definition)
    base = media.file.id |> Path.basename() |> Path.rootname()

    Enum.reduce_while(files, {:ok, %{}}, fn {version, file}, {:ok, added} ->
      key = "#{short}:#{version}"

      # a version that is the source itself (nothing to do for this definition) is the `max` file, not stored again
      if file.path == source.path do
        {:cont, {:ok, Map.put(added, key, max)}}
      else
        name = "#{base}.#{short}-#{version}#{Path.extname(file.filename)}"

        opts = [
          creator_id: media.creator_id,
          content_type: content_type(file.path),
          name: name
        ]

        case definition.store(%Versions{files: %{version => file}}, :store, opts) do
          {:ok, %{id: id}} ->
            {:cont, {:ok, Map.put(added, key, Definition.version_value(id, file.path))}}

          error ->
            # what was stored for this definition must not stay
            remove_stored(media.file, added)
            {:halt, error}
        end
      end
    end)
  end

  defp content_type(path) do
    case Files.extract_metadata(path) do
      {:ok, %{media_type: media_type}} -> media_type
      _ -> nil
    end
  end

  defp remove_stored(%Entrepot.Locator{} = locator, added) do
    for {_key, %{"id" => id}} <- added, id != locator.id do
      Files.entrepot_storage_apply(:delete, %{locator | id: id, metadata: %{}}, [])
    end
  end

  defp clean_temp(%{is_tempfile?: true, path: path}), do: File.rm(path)
  defp clean_temp(_), do: :ok

  # every live row that holds the same stored file lists the new versions: one statement, the keys merged into what each has
  defp update_rows(%Entrepot.Locator{id: id, storage: storage}, added) do
    storage_name = to_string(storage)

    from(m in Media,
      where:
        fragment("?->>'storage' = ?", m.file, ^storage_name) and
          fragment("?->>'id' = ?", m.file, ^id) and not is_nil(m.file) and is_nil(m.deleted_at),
      update: [
        set: [
          file:
            fragment(
              "jsonb_set(?, '{metadata}', COALESCE(? -> 'metadata', '{}'::jsonb) || ?)",
              m.file,
              m.file,
              type(^added, :map)
            )
        ]
      ]
    )
    |> repo().update_all([])
  end

  defp normalise_error({:error, _} = error), do: error
  defp normalise_error(other), do: {:error, other}
end
