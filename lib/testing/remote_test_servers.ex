# SPDX-License-Identifier: AGPL-3.0-only
# dev/test-only test helper, in `lib` so that other extensions' tests can use it: not compiled into prod releases at all
if Application.compile_env(:bonfire, :env) in [:test, :dev] do
  defmodule Bonfire.Files.RemoteTestServers do
    @moduledoc """
    Real local servers (`Bonfire.Common.HTTP.TestServer`) for the tests of what is fetched from a URL. Each is started for the test that calls it, allowlisted for the SSRF check in the calling process, and reports to the calling process what happened to it: `{tag, :hit}` for each request, and a count of what it sent when it ended, `{tag, :closed, sent}` when a write failed because the client closed the connection and `{tag, :finished, sent}` when it had nothing more to send. That is what shows how far a download got, and that a refusal closed the connection.

    The tests that use it swap the HTTP adapter to the real Finch one (the test env mocks it).
    """

    alias Bonfire.Common.HTTP.TestServer

    @chunk_size 64 * 1024
    @max_to_send 256 * 1024 * 1024

    @doc "Swaps the HTTP adapter to the real one for the calling test, and restores it when the test ends."
    def use_real_http_adapter do
      previous_adapter = Application.get_env(:tesla, :adapter)
      Application.put_env(:tesla, :adapter, {Tesla.Adapter.Finch, name: Bonfire.Finch})

      ExUnit.Callbacks.on_exit(fn ->
        if previous_adapter,
          do: Application.put_env(:tesla, :adapter, previous_adapter),
          else: Application.delete_env(:tesla, :adapter)
      end)
    end

    @doc "`body` padded with zeros up to `size` bytes."
    def pad(body, size), do: body <> :binary.copy(<<0>>, max(size - byte_size(body), 0))

    @doc "Answers every request with a whole body and the content type given (none when `nil`), which sets its content-length."
    def static_server(tag, content_type, body) do
      test_pid = self()

      start(fn conn ->
        send(test_pid, {tag, :hit})
        conn |> put_type(content_type) |> Plug.Conn.resp(200, body)
      end)
    end

    @doc "Answers every request with a status, and with the first chunk, padded to a full chunk, and then chunks of 64 KB until the client closes the connection (or 256 MB are sent)."
    def endless_server(tag, content_type, first, status \\ 200) do
      test_pid = self()

      start(fn conn ->
        send(test_pid, {tag, :hit})
        conn = conn |> put_type(content_type) |> Plug.Conn.send_chunked(status)
        first = pad(first, @chunk_size)

        case Plug.Conn.chunk(conn, first) do
          {:ok, conn} ->
            send_endless(conn, byte_size(first), test_pid, tag)

          {:error, _} ->
            send(test_pid, {tag, :closed, 0})
            conn
        end
      end)
    end

    defp send_endless(conn, sent, test_pid, tag) when sent >= @max_to_send do
      send(test_pid, {tag, :finished, sent})
      conn
    end

    defp send_endless(conn, sent, test_pid, tag) do
      case Plug.Conn.chunk(conn, :binary.copy(<<0>>, @chunk_size)) do
        {:ok, conn} ->
          send_endless(conn, sent + @chunk_size, test_pid, tag)

        {:error, _closed} ->
          send(test_pid, {tag, :closed, sent})
          conn
      end
    end

    @doc "A small chunk every `every` ms, `count` times at most, for as long as the client reads. Reports the number of chunks as `sent`."
    def slow_server(tag, count, every) do
      test_pid = self()

      start(fn conn ->
        send(test_pid, {tag, :hit})
        conn = conn |> put_type("application/octet-stream") |> Plug.Conn.send_chunked(200)
        trickle(conn, 0, count, every, test_pid, tag)
      end)
    end

    defp trickle(conn, sent, count, _every, test_pid, tag) when sent >= count do
      send(test_pid, {tag, :finished, sent})
      conn
    end

    defp trickle(conn, sent, count, every, test_pid, tag) do
      case Plug.Conn.chunk(conn, String.duplicate("x", 100)) do
        {:ok, conn} ->
          Process.sleep(every)
          trickle(conn, sent + 1, count, every, test_pid, tag)

        {:error, _closed} ->
          send(test_pid, {tag, :closed, sent})
          conn
      end
    end

    @doc "Sends `part` of a body and then drops the connection, so the body ends incomplete. Reports `{tag, :dropping}` before it does."
    def dropping_server(tag, content_type, part) do
      test_pid = self()

      start(fn conn ->
        send(test_pid, {tag, :hit})
        conn = conn |> put_type(content_type) |> Plug.Conn.send_chunked(200)
        {:ok, conn} = Plug.Conn.chunk(conn, part)
        send(test_pid, {tag, :dropping})
        Process.exit(self(), :kill)
        conn
      end)
    end

    @doc "The first `cut_times` requests get half of `body`, and then (after `stall` ms) the connection is dropped; the later ones get all of it. Each request is reported as `{tag, :hit, n}`, `n` being its number."
    def flaky_server(tag, content_type, body, cut_times, stall \\ 0) do
      test_pid = self()
      counter = :counters.new(1, [])

      start(fn conn ->
        :counters.add(counter, 1, 1)
        n = :counters.get(counter, 1)
        send(test_pid, {tag, :hit, n})
        conn = put_type(conn, content_type)

        if n <= cut_times do
          conn = Plug.Conn.send_chunked(conn, 200)
          {:ok, conn} = Plug.Conn.chunk(conn, binary_part(body, 0, div(byte_size(body), 2)))
          Process.sleep(stall)
          Process.exit(self(), :kill)
          conn
        else
          Plug.Conn.resp(conn, 200, body)
        end
      end)
    end

    @doc "The first `cut_times` requests get no answer at all: after `stall` ms the connection is dropped before any header is sent. The later ones get all of `body`. Each request is reported as `{tag, :hit, n}`, `n` being its number."
    def headerless_server(tag, content_type, body, cut_times, stall \\ 0) do
      test_pid = self()
      counter = :counters.new(1, [])

      start(fn conn ->
        :counters.add(counter, 1, 1)
        n = :counters.get(counter, 1)
        send(test_pid, {tag, :hit, n})

        if n <= cut_times do
          Process.sleep(stall)
          Process.exit(self(), :kill)
          conn
        else
          conn |> put_type(content_type) |> Plug.Conn.resp(200, body)
        end
      end)
    end

    @doc "Starts a server with the handler given, allowlists it for the SSRF check in the calling process, and returns its `%URI{}`."
    def start(handler) do
      port = TestServer.start(handler)
      Process.put(:ssrf_allow_hosts, ["127.0.0.1:#{port}" | Process.get(:ssrf_allow_hosts, [])])
      URI.parse("http://127.0.0.1:#{port}/file")
    end

    defp put_type(conn, nil), do: conn
    defp put_type(conn, type), do: Plug.Conn.put_resp_header(conn, "content-type", type)
  end
end
