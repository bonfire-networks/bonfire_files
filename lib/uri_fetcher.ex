defmodule Bonfire.Files.UriFetcher do
  @moduledoc """
  The `:entrepot, :uri_fetcher` of Bonfire: fetches the body of a `%URI{}` through `Bonfire.Common.HTTP`, which refuses a private or loopback host (unless allowlisted in `:ssrf_allow_hosts`) on every hop, caps the body size, and here follows a few redirects.
  """
  @behaviour Entrepot.Fetcher

  @max_redirects 3

  @impl Entrepot.Fetcher
  def fetch(%URI{} = uri, _opts \\ []),
    do: Bonfire.Common.HTTP.get_body(URI.to_string(uri), [], follow_redirects: @max_redirects)
end
