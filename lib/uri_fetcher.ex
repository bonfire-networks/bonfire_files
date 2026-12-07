defmodule Bonfire.Files.UriFetcher do
  @moduledoc """
  The `:entrepot, :uri_fetcher` of Bonfire: fetches the body of a `%URI{}` through `Bonfire.Common.HTTP`, which refuses a private or loopback host (unless allowlisted in `:ssrf_allow_hosts`) on every hop, caps the body size, and here follows a few redirects.

  `fetch_to_file/3` is the fetch of an upload: it streams the body to a file, and stops as soon as the response headers or the first bytes show the file would be refused.
  """
  @behaviour Entrepot.Fetcher

  use Bonfire.Common.Config
  import Untangle

  alias Bonfire.Common.HTTP
  alias Bonfire.Files
  alias Bonfire.Files.RemoteChecks

  @max_redirects 3

  # what a stream raises when the connection ended, or went quiet, before the body was whole, and what a request returns when that happens before the headers
  @incomplete_reasons [:closed, :timeout, :incomplete_body]

  @impl Entrepot.Fetcher
  def fetch(%URI{} = uri, _opts \\ []),
    do: Bonfire.Common.HTTP.get_body(URI.to_string(uri), [], follow_redirects: @max_redirects)

  @doc """
  The time the whole download of a file of at most `max_size` bytes may take, in milliseconds: a base (`:remote_fetch_deadline_base`) plus the time `max_size` takes at the minimum rate (`:remote_fetch_min_rate`, bytes per second). A server that sends a chunk just often enough not to time out cannot hold a fetch longer than this.
  """
  def deadline(max_size) do
    base = Config.get([:bonfire_files, :remote_fetch_deadline_base], to_timeout(minute: 2))
    min_rate = Config.get([:bonfire_files, :remote_fetch_min_rate], 100 * 1024)

    base + ceil(max_size * 1_000 / min_rate)
  end

  @doc "The most any fetch can take, in milliseconds: `deadline/1` for the largest file of any definition."
  def longest_deadline do
    nil |> cap() |> deadline()
  end

  @doc "The most bytes a fetch for this definition reads: its max file size (the largest of all definitions for `nil`), within the global body limit."
  def cap(definition), do: definition |> RemoteChecks.max_file_size() |> body_cap()

  @doc """
  Downloads `uri` to the file at `path`, as far as its checks allow, and returns `{:ok, path}`, or `{:error, reason}` with no file left.

  `definition` is the uploader the file is for (its allowed types and max size apply), or `nil` when it is chosen after the download from the type found in the bytes: the types and the largest size of all of them apply until the first bytes tell, and then the chosen one's.

  The checks, in order:

  - at the response headers (see `Bonfire.Files.RemoteChecks.check_headers/3`): the status, the Content-Type and the declared size. A refusal closes the connection before any of the body is read, and no file is created.
  - once the first bytes are written (the `:remote_sniff_bytes` config), or the body has ended if it is shorter (see `Bonfire.Files.RemoteChecks.sniff/2`): the type found in the bytes, and the pixels an image declares.
  - all along: the size so far, against the definition's max size and the global limit of `Bonfire.Common.HTTP.max_body_bytes/0`, and the total time (see `deadline/1`).

  A connection that drops or goes quiet before the headers is retried the same way. A body that ends incomplete (the connection closed or went quiet before it was whole) is never taken for a whole one: the file is removed and the whole fetch is tried once more, in the time that is left of the deadline (it is not reset), and a second failure is the error. A refusal (of the headers, of the first bytes, of the size) and the deadline itself are not retried.

  These checks save bandwidth and time and do not replace those on the whole file once it is downloaded, as a server can say anything in its headers.
  """
  def fetch_to_file(%URI{} = uri, path, definition) when is_binary(path) do
    cap = cap(definition)
    total = deadline(cap)
    started = System.monotonic_time(:millisecond)

    case attempt(uri, path, definition, cap, total) do
      # one more try, in the time that is left of the deadline (it is not reset), when a body ended before it was whole
      {:incomplete, reason} ->
        left = total - (System.monotonic_time(:millisecond) - started)

        if left > 0 do
          case attempt(uri, path, definition, cap, left) do
            {:incomplete, reason} -> failure(reason)
            result -> result
          end
        else
          failure(reason)
        end

      result ->
        result
    end
  end

  defp attempt(uri, path, definition, cap, deadline) do
    # how long a read may wait for the server; the adapter's own default (15 s) unless set
    receive_timeout =
      case Config.get([:bonfire_files, :remote_fetch_receive_timeout]) do
        timeout when is_integer(timeout) -> [receive_timeout: timeout]
        _ -> []
      end

    request_opts = [
      adapter: receive_timeout,
      follow_redirects: @max_redirects,
      max_body_bytes: cap,
      deadline: deadline,
      check_headers: fn status, headers ->
        case RemoteChecks.check_headers(status, headers, definition) do
          # a fallback type: the first bytes decide
          :sniff -> :ok
          other -> other
        end
      end
    ]

    # a server that can choose what to send is told what is taken, and is refused for what it sends anyway (see `RemoteChecks.check_headers/3`)
    headers = [{"accept", RemoteChecks.accept_header(definition)}]

    case HTTP.get_stream(URI.to_string(uri), headers, request_opts) do
      {:ok, %{headers: headers, body: body}} ->
        write_to_file(body, headers, path, definition, cap)

      {:error, :body_too_large} ->
        {:error, Files.file_too_large(cap)}

      # the connection dropped or went quiet before the headers: tried once more like a body cut short
      {:error, reason} when reason in @incomplete_reasons ->
        {:incomplete, reason}

      {:error, _reason} = refusal ->
        refusal
    end
  end

  defp body_cap(:all), do: HTTP.max_body_bytes()
  defp body_cap(max_size), do: min(trunc(max_size), HTTP.max_body_bytes())

  defp write_to_file(body, headers, path, definition, cap) do
    window = Config.get([:bonfire_files, :remote_sniff_bytes], 64 * 1024)
    {:ok, fd} = :file.open(path, [:write, :binary, :raw])

    state = %{
      fd: fd,
      path: path,
      headers: headers,
      window: window,
      written: 0,
      sniffed?: false,
      definition: definition,
      max_size: RemoteChecks.max_file_size(definition)
    }

    result =
      try do
        case Enum.reduce_while(body, state, &write_chunk/2) do
          %{} = state -> finish(state)
          {:error, _reason} = refusal -> refusal
        end
      rescue
        e in Bonfire.Common.HTTP.Error ->
          cond do
            e.reason == :body_too_large -> {:error, Files.file_too_large(cap)}
            e.reason in @incomplete_reasons -> {:incomplete, e.reason}
            true -> failure(e.reason)
          end
      after
        :file.close(fd)
      end

    case result do
      :ok ->
        {:ok, path}

      failed ->
        File.rm(path)
        failed
    end
  end

  defp failure(reason) do
    # `error/2` with a label returns the label, which would lose the reason
    error(reason, "The remote file could not be downloaded")
    {:error, reason}
  end

  defp write_chunk(chunk, state) do
    written = state.written + byte_size(chunk)

    with :ok <- :file.write(state.fd, chunk),
         state = %{state | written: written},
         :ok <- check_size(state),
         {:ok, state} <- maybe_sniff(state) do
      {:cont, state}
    else
      {:error, _reason} = refusal -> {:halt, refusal}
    end
  end

  defp maybe_sniff(%{sniffed?: false, written: written, window: window} = state)
       when written >= window,
       do: sniff(state)

  defp maybe_sniff(state), do: {:ok, state}

  # the body ended before the window was written
  defp finish(%{sniffed?: false} = state) do
    with {:ok, state} <- sniff(state), do: check_size(state)
  end

  defp finish(state), do: check_size(state)

  defp sniff(state) do
    with {:ok, definition} <- RemoteChecks.sniff(state.path, state.definition) do
      state = %{
        state
        | sniffed?: true,
          definition: definition,
          max_size: RemoteChecks.max_file_size(definition)
      }

      # the definition chosen by the bytes may allow less than the largest one that applied until now
      with :ok <- RemoteChecks.check_declared_size(state.headers, state.max_size),
           :ok <- check_size(state) do
        {:ok, state}
      end
    end
  end

  defp check_size(%{max_size: max_size, written: written})
       when is_number(max_size) and written > max_size,
       do: {:error, Files.file_too_large(max_size)}

  defp check_size(_state), do: :ok
end
