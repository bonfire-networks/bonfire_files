defmodule Bonfire.Files.OriginalHash do
  @moduledoc """
  The hash of the bytes of an uploaded file, as it arrived and before any transformation, recorded in the Media's `metadata["original_hash"]` so a later upload of the same bytes can reuse the file already stored.

  The value is `"<algorithm>:<lowercase hex>"`. The algorithm and the encoding are set in this module only: a row written earlier keeps the prefix it was written with.
  """

  @algorithm :sha256
  @chunk_size 65_536

  @doc "The hash of the file at `path`, read in chunks so a big file is never loaded whole. `{:error, reason}` if it cannot be read."
  def of_file(path) when is_binary(path) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, device} ->
        try do
          device |> read_chunks(:crypto.hash_init(@algorithm)) |> finish()
        after
          File.close(device)
        end

      {:error, _} = error ->
        error
    end
  end

  defp read_chunks(device, state) do
    case :file.read(device, @chunk_size) do
      {:ok, data} -> read_chunks(device, :crypto.hash_update(state, data))
      :eof -> {:ok, :crypto.hash_final(state)}
      {:error, _} = error -> error
    end
  end

  defp finish({:ok, digest}), do: {:ok, "#{@algorithm}:" <> encode(digest)}
  defp finish({:error, _} = error), do: error

  defp encode(digest), do: Base.encode16(digest, case: :lower)
end
