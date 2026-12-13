# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.UriFetcherChecksTest do
  @moduledoc """
  A remote file is downloaded to a file only as far as its checks allow: a type or size the definition does not accept is refused from the response headers or from the first bytes, and the download stops there. The servers here are real local ones (see `Bonfire.Files.RemoteTestServers`), and what they report (a write that fails because the client closed the connection, and how much they had sent) shows how far a download got.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.RemoteTestServers

  alias Bonfire.Files.{ImageUploader, UriFetcher, VideoUploader}

  @fixtures Path.expand("fixtures", __DIR__)
  @png File.read!(Path.join(@fixtures, "150.png"))
  @pdf File.read!(Path.join(@fixtures, "doc.pdf"))
  @exe File.read!(Path.join(@fixtures, "not-a-virus.exe"))
  @mp4 File.read!(Path.join(@fixtures, "spaghetti.mp4"))

  # socket buffers on both sides hold a few MB; far under what the server was ready to send
  @max_sent_before_close 24 * 1024 * 1024

  # a definition that allows every type, with a size limit
  defmodule SmallAny do
    def allowed_media_types, do: :all
    def max_file_size, do: 500_000
  end

  defmodule LargeAny do
    def allowed_media_types, do: :all
    def max_file_size, do: 5_000_000
  end

  setup do
    use_real_http_adapter()

    path = Path.join(System.tmp_dir!(), "fetch_to_file_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(path) end)

    {:ok, path: path}
  end

  defp assert_closed_early(tag) do
    assert_receive {^tag, :closed, sent}, 10_000

    assert sent < @max_sent_before_close,
           "the server could send #{div(sent, 1024 * 1024)} MB before the client closed the connection"
  end

  defp assert_no_file(path), do: refute(File.exists?(path), "a file is left at #{path}")

  describe "Content-Type" do
    test "an allowed type passes and the body is downloaded to the path (control)", %{path: path} do
      uri = static_server(:s, "image/png", @png)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert File.read!(path) == @png
      assert_receive {:s, :hit}
    end

    test "a type the definition does not allow is refused at the headers: no body read, no file",
         %{path: path} do
      uri = endless_server(:s, "application/x-shockwave-flash", @png)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_closed_early(:s)
      assert_no_file(path)
    end

    # the fallback types, with a missing header in the list as nil
    for type <- [
          nil,
          "application/octet-stream",
          "binary/octet-stream",
          "application/unknown",
          "text/plain"
        ] do
      test "#{inspect(type)}: a body that sniffs as an allowed type passes", %{path: path} do
        uri = static_server(:s, unquote(type), @png)

        assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
        assert File.read!(path) == @png
      end

      test "#{inspect(type)}: a body that sniffs as a type that is not allowed is refused after the first window",
           %{path: path} do
        uri = endless_server(:s, unquote(type), @pdf)

        assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
                 UriFetcher.fetch_to_file(uri, path, ImageUploader)

        assert_closed_early(:s)
        assert_no_file(path)
      end
    end

    test "a body that sniffs as another type than its Content-Type is refused after the first window",
         %{path: path} do
      uri = endless_server(:s, "image/png", @pdf)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_closed_early(:s)
      assert_no_file(path)
    end
  end

  describe "size, with a definition" do
    setup do
      Process.put([:bonfire_files, :max_image_serving_size], 1)
      Process.put([:bonfire_files, :image_upload_ratio], 1)
      :ok
    end

    test "a content-length over the definition's size is refused at the headers, with no file",
         %{path: path} do
      uri = static_server(:s, "image/png", pad(@png, 1_300_000))

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_no_file(path)
    end

    test "a body with no content-length that goes over the definition's size stops at the count, and no file is left",
         %{path: path} do
      uri = endless_server(:s, "image/png", @png)

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_closed_early(:s)
      assert_no_file(path)
    end

    test "the global limit still applies when the definition's size is larger", %{path: path} do
      Process.put([:bonfire_files, :max_user_video_file_size], 20)
      Process.put([:bonfire, :http, :max_body_bytes], 300_000)
      uri = endless_server(:s, "video/mp4", @mp4)

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, VideoUploader)

      assert_closed_early(:s)
      assert_no_file(path)
    end
  end

  describe "no definition given" do
    setup do
      # images 1 MB, videos 2 MB, documents 1 MB
      Process.put([:bonfire_files, :max_image_serving_size], 1)
      Process.put([:bonfire_files, :image_upload_ratio], 1)
      Process.put([:bonfire_files, :max_user_video_file_size], 2)
      Process.put([:bonfire_files, :max_upload_size], 1)
      :ok
    end

    test "an image over the image definition's size, under the largest, with a content-length: refused right after the first window",
         %{path: path} do
      uri = static_server(:s, "image/png", pad(@png, 1_300_000))

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, nil)

      assert_no_file(path)
    end

    test "the same body with no content-length is stopped by the running count at the image definition's size",
         %{path: path} do
      uri = endless_server(:s, "image/png", @png)

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, nil)

      assert_closed_early(:s)
      assert_no_file(path)
    end

    test "a video of the same size passes, as the video definition allows more (control)", %{
      path: path
    } do
      body = pad(@mp4, 1_300_000)
      uri = static_server(:s, "video/mp4", body)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, nil)
      assert File.stat!(path).size == byte_size(body)
    end

    test "a body whose type no definition accepts is refused after the first window", %{
      path: path
    } do
      uri = endless_server(:s, "application/octet-stream", @exe)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               UriFetcher.fetch_to_file(uri, path, nil)

      assert_closed_early(:s)
      assert_no_file(path)
    end
  end

  describe "the total deadline" do
    test "is the base plus the time the max size takes at the minimum rate" do
      assert_in_delta UriFetcher.deadline(5 * 1024 * 1024), to_timeout(second: 171), 1_000
      assert_in_delta UriFetcher.deadline(20 * 1024 * 1024), to_timeout(second: 325), 1_000

      Process.put([:bonfire_files, :remote_fetch_deadline_base], 10_000)
      Process.put([:bonfire_files, :remote_fetch_min_rate], 1_000)
      assert UriFetcher.deadline(5_000) == 15_000
    end

    # 1 s of base, and the 500 KB of the small definition take 1 s at the rate
    defp short_deadline do
      Process.put([:bonfire_files, :remote_fetch_deadline_base], 1_000)
      Process.put([:bonfire_files, :remote_fetch_min_rate], 500_000)
    end

    test "a slow body that arrives in time passes, whole", %{path: path} do
      short_deadline()
      # 4 chunks, 300 ms apart, each far under the receive timeout
      uri = slow_server(:s, 4, 300)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, SmallAny)
      assert File.stat!(path).size == 400
    end

    test "a body still coming past the deadline is an error, the connection is closed, and no file is left",
         %{path: path} do
      short_deadline()
      uri = slow_server(:s, 10, 300)

      started = System.monotonic_time(:millisecond)
      assert {:error, :deadline_exceeded} = UriFetcher.fetch_to_file(uri, path, SmallAny)
      assert System.monotonic_time(:millisecond) - started < 2_900

      assert_receive {:s, :closed, sent}, 10_000
      assert sent < 10
      assert_no_file(path)
    end

    test "follows the size that applies: the same slow body passes for a definition with a larger size",
         %{path: path} do
      short_deadline()

      assert {:error, :deadline_exceeded} =
               UriFetcher.fetch_to_file(slow_server(:small, 10, 300), path, SmallAny)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(slow_server(:large, 10, 300), path, LargeAny)
      assert File.stat!(path).size == 1_000
    end
  end

  describe "the Accept header" do
    # the Accept header the server got, split into its types
    defp accepted_by(path, definition) do
      test_pid = self()

      uri =
        start(fn conn ->
          send(test_pid, {:accept, Plug.Conn.get_req_header(conn, "accept")})

          conn
          |> Plug.Conn.put_resp_header("content-type", "image/png")
          |> Plug.Conn.resp(200, @png)
        end)

      UriFetcher.fetch_to_file(uri, path, definition)
      assert_receive {:accept, [accept]}, 5_000
      accept
    end

    test "is made from the definition's allowed types", %{path: path} do
      accept = accepted_by(path, ImageUploader)

      assert String.split(accept, ", ") == ImageUploader.allowed_media_types()
    end

    test "is made from the types of all the definitions when none is given", %{path: path} do
      accept = accepted_by(path, nil)

      assert String.split(accept, ", ") == Bonfire.Files.RemoteChecks.allowed_media_types(nil)
    end

    test "is */* for a definition that allows every type", %{path: path} do
      assert accepted_by(path, SmallAny) == "*/*"
    end

    test "and the refusal agree: each type it names passes the headers check, and one it does not name is refused",
         %{path: path} do
      for definition <- [ImageUploader, VideoUploader, nil] do
        accept = accepted_by(path, definition)

        for type <- String.split(accept, ", ") do
          assert :ok =
                   Bonfire.Files.RemoteChecks.check_headers(
                     200,
                     [{"content-type", type}],
                     definition
                   )
        end

        refute accept =~ "application/x-shockwave-flash"

        assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
                 Bonfire.Files.RemoteChecks.check_headers(
                   200,
                   [{"content-type", "application/x-shockwave-flash"}],
                   definition
                 )
      end
    end
  end

  describe "retry" do
    test "a body cut short once is fetched again, and the whole file is kept", %{path: path} do
      uri = flaky_server(:s, "image/png", @png, 1)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert File.read!(path) == @png

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
    end

    test "a receive timeout in the middle of the body is retried, and the whole file is kept", %{
      path: path
    } do
      Process.put([:bonfire_files, :remote_fetch_receive_timeout], 300)

      # the first try goes quiet for 3 s: it is the receive timeout that ends it, not the server dropping the connection
      uri = flaky_server(:s, "image/png", @png, 1, 3_000)

      started = System.monotonic_time(:millisecond)
      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert File.read!(path) == @png

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
    end

    test "a body cut short twice is an error, after 2 requests, with no file left", %{path: path} do
      uri = flaky_server(:s, "image/png", @png, 2)

      assert {:error, _} = UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
      assert_no_file(path)
    end

    test "a header refusal is not retried", %{path: path} do
      uri = endless_server(:s, "application/x-shockwave-flash", @png)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_receive {:s, :hit}
      refute_receive {:s, :hit}, 300
    end

    test "a sniff refusal is not retried", %{path: path} do
      uri = endless_server(:s, "image/png", @pdf)

      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_receive {:s, :hit}
      refute_receive {:s, :hit}, 300
    end

    test "a body over the size is not retried", %{path: path} do
      Process.put([:bonfire_files, :max_image_serving_size], 1)
      Process.put([:bonfire_files, :image_upload_ratio], 1)
      uri = endless_server(:s, "image/png", @png)

      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_receive {:s, :hit}
      refute_receive {:s, :hit}, 300
    end

    test "the deadline is not retried", %{path: path} do
      Process.put([:bonfire_files, :remote_fetch_deadline_base], 1_000)
      Process.put([:bonfire_files, :remote_fetch_min_rate], 500_000)
      uri = slow_server(:s, 10, 300)

      assert {:error, :deadline_exceeded} = UriFetcher.fetch_to_file(uri, path, SmallAny)

      assert_receive {:s, :hit}
      refute_receive {:s, :hit}, 300
    end

    test "the retry has what is left of the deadline, which it does not reset", %{path: path} do
      # a deadline of 2 s, and a server that holds each try for 1.5 s before it drops the connection
      Process.put([:bonfire_files, :remote_fetch_deadline_base], 1_000)
      Process.put([:bonfire_files, :remote_fetch_min_rate], 500_000)
      uri = flaky_server(:s, "application/octet-stream", String.duplicate("x", 1_000), 2, 1_500)

      started = System.monotonic_time(:millisecond)
      assert {:error, :deadline_exceeded} = UriFetcher.fetch_to_file(uri, path, SmallAny)
      assert System.monotonic_time(:millisecond) - started < 2_800

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      assert_no_file(path)
    end

    test "a connection dropped before the headers is fetched again, and the whole file is kept",
         %{
           path: path
         } do
      uri = headerless_server(:s, "image/png", @png, 1)

      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert File.read!(path) == @png

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
    end

    test "a connection dropped before the headers twice is an error, after 2 requests, with no file",
         %{
           path: path
         } do
      uri = headerless_server(:s, "image/png", @png, 2)

      assert {:error, _} = UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
      assert_no_file(path)
    end

    test "a wait for the headers that times out is retried once", %{path: path} do
      Process.put([:bonfire_files, :remote_fetch_receive_timeout], 300)

      # the first try is quiet for 3 s: the receive timeout ends it, not the server dropping the connection
      uri = headerless_server(:s, "image/png", @png, 1, 3_000)

      started = System.monotonic_time(:millisecond)
      assert {:ok, ^path} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert System.monotonic_time(:millisecond) - started < 2_000
      assert File.read!(path) == @png

      assert_receive {:s, :hit, 1}
      assert_receive {:s, :hit, 2}
      refute_receive {:s, :hit, 3}, 300
    end
  end

  describe "failures" do
    test "a body that fails midway is an error and no file is left", %{path: path} do
      uri = dropping_server(:s, "image/png", binary_part(@png, 0, 100))

      assert {:error, reason} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert reason != nil
      assert_receive {:s, :dropping}
      assert_no_file(path)
    end

    test "a header refusal is an error with no body read past the headers and no file created",
         %{path: path} do
      uri = endless_server(:s, "application/x-shockwave-flash", @png)

      assert {:error, _} = UriFetcher.fetch_to_file(uri, path, ImageUploader)
      assert_closed_early(:s)
      assert_no_file(path)
    end

    test "a status other than 200 is an error, with no file", %{path: path} do
      test_pid = self()

      uri =
        start(fn conn ->
          send(test_pid, {:s, :hit})
          Plug.Conn.resp(conn, 404, "no")
        end)

      assert {:error, {:unexpected_status, 404}} =
               UriFetcher.fetch_to_file(uri, path, ImageUploader)

      assert_no_file(path)
    end

    test "a caller that dies mid-download closes the connection", %{path: path} do
      uri = endless_server(:s, "image/png", @png)
      test_pid = self()
      allowed = Process.get(:ssrf_allow_hosts)

      caller =
        spawn(fn ->
          Process.put(:ssrf_allow_hosts, allowed)
          # a size that is never reached, so that the download goes on until the caller is stopped
          Process.put([:bonfire_files, :max_image_serving_size], 10_000)
          Process.put([:bonfire_files, :image_upload_ratio], 1)
          send(test_pid, :calling)
          UriFetcher.fetch_to_file(uri, path, ImageUploader)
        end)

      assert_receive :calling
      assert_receive {:s, :hit}, 5_000
      Process.sleep(200)
      Process.exit(caller, :kill)

      assert_closed_early(:s)
    end
  end
end
