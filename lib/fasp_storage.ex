# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.FaspStorage do
  @moduledoc """
  The Entrepot storage of a file that a media provider (a FASP with `rms`) holds for us. A `Bonfire.Files.Media` row gets a locator for it (`id` is `<Peer id>/<request_id>` of the hold, see `Bonfire.Files.Fasp.locator_id/1`) when its hold turns `:ok` (see `Bonfire.Files.Fasp.check_hold/1`), so pages show it as a file and `/files/redir` resolves it as it does any locator.

  The file is not here: it is served by the provider at a URL we sign (`Bonfire.Files.Fasp.public_url/1`), and read from there. Nothing is stored through this module: the provider fetches the original itself.

  Limits: a provider that has since lost the file is not noticed (the URL is built, not checked); the locator's `id` names the provider and the hold's request id, so providers that issue the same request id are told apart, and an id that is only a request id (none was ever stored) answers `nil`; deleting a locator does nothing here (asking the provider to delete is a separate step); there are no versions, only the original.
  """
  @behaviour Entrepot.Storage

  alias Bonfire.Files.Fasp
  alias Entrepot.Storage

  @impl Storage
  def url(id, _opts \\ []), do: Fasp.public_url(id)

  @impl Storage
  def path(_id, _opts \\ []), do: nil

  @impl Storage
  def read(id, _opts \\ []) do
    case url(id) do
      url when is_binary(url) ->
        Bonfire.Common.HTTP.get_body(url, [], follow_redirects: 3)

      _ ->
        {:error, "The provider's URL for #{id} could not be built"}
    end
  end

  @impl Storage
  def stream(id, opts \\ []) do
    case read(id, opts) do
      {:ok, body} -> [body]
      {:error, reason} -> raise "Could not read the provider's file #{id}: #{inspect(reason)}"
    end
  end

  @impl Storage
  def put(_upload, _opts \\ []),
    do:
      {:error,
       "A file is not stored through here: the media provider fetches it from its origin itself"}

  @impl Storage
  def delete(_id, _opts \\ []), do: :ok

  @impl Storage
  def exists?(id, _opts \\ []), do: is_binary(url(id))
end
