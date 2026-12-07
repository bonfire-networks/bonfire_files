defmodule Bonfire.Files.MoveTestStorage do
  @moduledoc """
  A test storage that is Disk under another root (`tmp/move_test_storage`), so a file moved to it keeps its id.

  What the next `put` does is set in the calling process's dictionary under `:move_test_storage`: `:error` (nothing is written, an error is given) or `:truncate` (the file is written one byte short).
  """
  @behaviour Entrepot.Storage

  alias Entrepot.Storages.Disk

  @root "tmp/move_test_storage"

  def root, do: @root

  defp opts(opts), do: Keyword.put(opts, :root_dir, @root)

  @impl true
  def put(upload, opts \\ []) do
    case Process.get(:move_test_storage) do
      :error ->
        {:error, "the test storage refuses"}

      mode ->
        with {:ok, id} <- Disk.put(upload, opts(opts)) do
          if mode == :truncate do
            path = Disk.path(id, opts([]))
            File.write!(path, binary_part(File.read!(path), 0, File.stat!(path).size - 1))
          end

          {:ok, id}
        end
    end
  end

  @impl true
  def delete(id, opts \\ []), do: Disk.delete(id, opts(opts))

  @impl true
  def exists?(id, opts \\ []), do: Disk.exists?(id, opts(opts))

  @impl true
  def stream(id, opts \\ []), do: Disk.stream(id, opts(opts))

  @impl true
  def read(id, opts \\ []), do: Disk.read(id, opts(opts))

  @impl true
  def url(id, opts \\ []), do: Disk.url(id, opts(opts))

  @impl true
  def path(id, opts \\ []), do: Disk.path(id, opts(opts))
end
