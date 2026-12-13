# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.UrlUploadChecksTest do
  @moduledoc """
  Media added by URL is refused as soon as its response headers or first bytes show it is of a type or size its uploader does not take, without downloading it whole, and the person gets the refusal (the type or the size) instead of a generic "cannot be fetched". The sites are real local servers (see `Bonfire.Files.RemoteTestServers`), which report whether the download was stopped (the connection closed) or went on to the end.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  import Bonfire.Files.RemoteTestServers

  alias Bonfire.Files
  alias Bonfire.Files.ImageUploader

  @png File.read!(Bonfire.Files.Simulation.icon_file().path)
  @pdf File.read!(Path.expand("fixtures/doc.pdf", __DIR__))

  # socket buffers on both sides hold a few MB; far under what the server was ready to send
  @max_sent_before_close 24 * 1024 * 1024

  setup do
    use_real_http_adapter()

    # the global limit is raised above what the server may send, so a download that is not stopped by the checks goes on to the end
    Process.put([:bonfire, :http, :max_body_bytes], 300 * 1024 * 1024)
    {:ok, me: fake_user!()}
  end

  defp upload(me, uri, module \\ ImageUploader),
    do: Files.upload(module, me, URI.to_string(uri), %{}, skip_fetching_remote: false)

  defp temp_files,
    do:
      System.tmp_dir!()
      |> File.ls!()
      |> Enum.filter(&String.starts_with?(&1, "bonfire_url_upload_"))

  defp assert_closed_early(tag) do
    assert_receive {^tag, :closed, sent}, 10_000
    refute_received {^tag, :finished, _}

    assert sent < @max_sent_before_close,
           "the server could send #{div(sent, 1024 * 1024)} MB before the client closed the connection"
  end

  test "a PNG URL is uploaded, and the stored media has its type and a size (control)", %{me: me} do
    uri = static_server(:s, "image/png", @png)
    before = temp_files()

    assert {:ok, media} = upload(me, uri)
    assert media.media_type == "image/png"
    assert media.size > 0
    assert temp_files() -- before == []
  end

  test "a PDF URL for the image uploader is refused with the type error, the download is stopped, and no temp file is left",
       %{me: me} do
    uri = endless_server(:s, "application/pdf", @pdf)
    before = temp_files()

    assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} = upload(me, uri)

    assert_closed_early(:s)
    assert temp_files() -- before == []
  end

  test "an over-size image is refused with the size error, the download is stopped, and no temp file is left",
       %{me: me} do
    Process.put([:bonfire_files, :max_image_serving_size], 1)
    Process.put([:bonfire_files, :image_upload_ratio], 1)
    uri = endless_server(:s, "image/png", @png)
    before = temp_files()

    assert {:error, %Bonfire.Fail{code: :file_too_large}} = upload(me, uri)

    assert_closed_early(:s)
    assert temp_files() -- before == []
  end

  test "a body that sniffs as another type than the one it says is refused after its first bytes",
       %{me: me} do
    uri = endless_server(:s, "image/png", @pdf)
    before = temp_files()

    assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} = upload(me, uri)

    assert_closed_early(:s)
    assert temp_files() -- before == []
  end

  describe "the location check" do
    @gps_pdf File.read!(Path.expand("fixtures/gps/gps.pdf", __DIR__))

    if System.find_executable("exiftool") do
      test "a PDF with a location is refused, unless the caller skips the location check", %{
        me: me
      } do
        uri = static_server(:s, "application/pdf", @gps_pdf)
        url = URI.to_string(uri)
        opts = [skip_fetching_remote: false]

        assert {:error, %Bonfire.Fail{code: :location_metadata}} =
                 Files.upload(Files.DocumentUploader, me, url, %{}, opts)

        assert {:ok, media} =
                 Files.upload(
                   Files.DocumentUploader,
                   me,
                   url,
                   %{},
                   [skip_location_check: true] ++ opts
                 )

        assert media.file
      end

      test "an image with a location is still stripped by its own transform when the check is skipped",
           %{me: me} do
        on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)
        gps_jpg = File.read!(Path.expand("fixtures/gps/gps.jpg", __DIR__))
        uri = static_server(:s, "image/jpeg", gps_jpg)

        assert gps_tags(Path.expand("fixtures/gps/gps.jpg", __DIR__)) != [],
               "control: the fixture carries a location"

        assert {:ok, media} =
                 Files.upload(ImageUploader, me, URI.to_string(uri), %{},
                   skip_fetching_remote: false,
                   skip_location_check: true
                 )

        assert media.file

        stored =
          Path.wildcard("data/uploads/#{me.id}/**/*") |> Enum.filter(&File.regular?/1)

        assert stored != []
        for path <- stored, do: assert(gps_tags(path) == [], "#{path} keeps a location")
      end

      defp gps_tags(path) do
        {out, _} =
          System.cmd("exiftool", ["-a", "-G1", "-s", "-ee", path], stderr_to_stdout: true)

        out
        |> String.split("\n", trim: true)
        # the `System` group has the file's own name, whose random id can spell "GPS"
        |> Enum.reject(&String.starts_with?(&1, "[System]"))
        |> Enum.filter(&(&1 =~ ~r/GPS|Location|Coordinates/i))
      end
    end
  end

  describe "a declared size" do
    alias Bonfire.Files.RemoteChecks

    test "over the maximum is refused, at or under it passes, and anything else passes" do
      assert {:error, %Bonfire.Fail{code: :file_too_large}} =
               RemoteChecks.check_declared_size(10, 5)

      assert :ok = RemoteChecks.check_declared_size(5, 5)
      assert :ok = RemoteChecks.check_declared_size("10", 5)
      assert :ok = RemoteChecks.check_declared_size(nil, 5)
      assert :ok = RemoteChecks.check_declared_size(10, :all)
    end
  end

  test "an URL that cannot be fetched is still the generic error", %{me: me} do
    uri =
      start(fn conn -> Plug.Conn.resp(conn, 404, "no") end)

    assert {:error, "This URL cannot be fetched."} = upload(me, uri)
  end
end
