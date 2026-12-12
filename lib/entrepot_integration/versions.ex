defmodule Bonfire.Files.Versions do
  @moduledoc "The files made for one upload by its definition, as `%{version => %{path: path, filename: filename}}`. A version can have any name; `:default` is the file the row is stored under."
  defstruct files: %{}

  @doc "The `%{path, filename}` of a version, or `nil`."
  def file(%__MODULE__{files: files}, version), do: Map.get(files, version)
end

defimpl Entrepot.Upload, for: Bonfire.Files.Versions do
  use Arrows
  import Untangle

  def path(versions) do
    path = get_path(versions)

    case is_binary(path) and File.exists?(path) do
      false ->
        error(path, "Source file does not exist")
        nil

      true ->
        path
    end
  end

  # it has a path
  def stream(_versions, _opts), do: nil

  # the default file, else the thumbnail, else the one version it holds (the nested stores of an extra version)
  defp file(%{files: files}),
    do: files[:default] || files[:thumbnail] || files |> Map.values() |> List.first()

  defp get_path(versions), do: (file(versions) || %{}) |> Map.get(:path)

  def contents(versions) do
    case path(versions)
         ~> File.read() do
      {:error, reason} -> {:error, "Could not read file: #{reason}"}
      success_tuple -> success_tuple
    end
  end

  def name(versions), do: (file(versions) || %{}) |> Map.get(:filename)
end
