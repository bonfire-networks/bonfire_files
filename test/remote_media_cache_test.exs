# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteMediaCacheTest do
  @moduledoc """
  The local cache of remote media: the files it stores on the rows of attachments that were first saved as links to their origin, and the jobs that queue that.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  describe "queueing the jobs" do
    use Oban.Testing, repo: Bonfire.Common.Repo

    alias Bonfire.Files
    alias Bonfire.Files.{DocumentUploader, ImageUploader, RemoteMedia, RemoteMediaWorker}

    defp row(me, url, media_type \\ "image/png", module \\ ImageUploader) do
      assert {:ok, row} =
               Files.save_url_as_media(
                 me,
                 url,
                 %{media_type: media_type, client_name: url},
                 module
               )

      row
    end

    defp queued_ids,
      do:
        all_enqueued(worker: RemoteMediaWorker) |> Enum.map(& &1.args["media_id"]) |> Enum.sort()

    test "one job for each link to a remote file, none for a link preview or for a nil" do
      me = fake_user!()
      a = row(me, "https://example.com/a.png")
      b = row(me, "https://example.com/b.png")
      link = row(me, "https://example.com/page", "link", DocumentUploader)

      assert [_, _] = RemoteMedia.queue([a, [b, nil], link, nil], scope: :direct)

      assert queued_ids() == Enum.sort([a.id, b.id])
      assert [%{queue: "remote_media"} | _] = all_enqueued(worker: RemoteMediaWorker)
    end

    test "each job carries the given user as `user_id`, next to its `media_id`, and none when no user is given" do
      me = fake_user!()
      other = fake_user!()
      a = row(me, "https://example.com/uid-a.png")
      b = row(me, "https://example.com/uid-b.png")

      assert [_] = RemoteMedia.queue(a, scope: :direct, user_id: other.id)

      assert [%{args: %{"media_id" => media_id, "user_id" => user_id}}] =
               all_enqueued(worker: RemoteMediaWorker)

      assert media_id == a.id
      assert user_id == other.id

      assert [_] = RemoteMedia.queue(b, scope: :direct)

      assert %{args: args} =
               all_enqueued(worker: RemoteMediaWorker)
               |> Enum.find(&(&1.args["media_id"] == b.id))

      assert args == %{"media_id" => b.id}
    end

    test "no job for a row that has its file" do
      import Bonfire.Files.RemoteTestServers
      use_real_http_adapter()
      me = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)

      png = File.read!(Bonfire.Files.Simulation.icon_file().path)
      filled = row(me, URI.to_string(static_server(:s, "image/png", png)))
      assert {:ok, filled} = Files.cache_remote(filled)

      assert [] == RemoteMedia.queue(filled, scope: :direct)
      assert [] == RemoteMedia.queue([], scope: :direct)
      assert queued_ids() == []
    end

    test "the scope and the knobs decide, per row and per kind" do
      alias Bonfire.Common.Config
      alias Bonfire.Files.RemoteMediaPresets

      Config.put([RemoteMediaPresets, :preset], :default)
      Config.put([RemoteMediaPresets, :values], %{})

      on_exit(fn ->
        Config.put([RemoteMediaPresets, :preset], :default)
        Config.put([RemoteMediaPresets, :values], %{})
      end)

      me = fake_user!()
      image = row(me, "https://example.com/scope.png")
      video = row(me, "https://example.com/scope.mp4", "video/mp4", Bonfire.Files.VideoUploader)
      pdf = row(me, "https://example.com/scope.pdf", "application/pdf", DocumentUploader)
      rows = [image, video, pdf]

      # the baseline keeps private media here and loads public media from its origin
      assert [] == RemoteMedia.queue(rows, scope: :public)
      assert queued_ids() == []

      assert [_, _, _] = RemoteMedia.queue(rows, scope: :direct)
      assert queued_ids() == Enum.sort([image.id, video.id, pdf.id])

      assert [_, _, _] = RemoteMedia.queue(rows, scope: :non_public)

      # a preset that keeps a copy of everything, but not of public videos
      Config.put([RemoteMediaPresets, :preset], :all)
      Config.put([RemoteMediaPresets, :values], %{public_video: :origin})
      assert [_, _] = RemoteMedia.queue(rows, scope: :public)

      # no scope, or one that is unknown, loads from the origin
      assert [] == RemoteMedia.queue(rows, scope: nil)
      assert [] == RemoteMedia.queue(rows)
    end
  end

  describe "marking the rows a page shows as links" do
    alias Bonfire.Common.Config
    alias Bonfire.Files
    alias Bonfire.Files.{DocumentUploader, ImageUploader, RemoteMedia, RemoteMediaPresets}

    setup do
      # Config is global: start from the default preset
      Config.put([RemoteMediaPresets, :preset], :default)
      Config.put([RemoteMediaPresets, :values], %{})

      on_exit(fn ->
        Config.put([RemoteMediaPresets, :preset], :default)
        Config.put([RemoteMediaPresets, :values], %{})
      end)

      {:ok, me: fake_user!()}
    end

    defp hotlink_row(me, url, media_type \\ "image/png", module \\ ImageUploader) do
      assert {:ok, row} =
               Files.save_url_as_media(
                 me,
                 url,
                 %{media_type: media_type, client_name: url},
                 module
               )

      row
    end

    test "a row to be cached and not yet stored is pending, in a list or alone", %{me: me} do
      a = hotlink_row(me, "https://example.com/pend-a.png")
      b = hotlink_row(me, "https://example.com/pend-b.png")

      refute RemoteMedia.pending?(a)

      assert [pa, pb] = RemoteMedia.mark_pending([a, b], :direct)
      assert RemoteMedia.pending?(pa) and RemoteMedia.pending?(pb)
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(a, :non_public))
      # the mark is in memory only
      refute RemoteMedia.pending?(a)
    end

    test "not a row the knobs load from its origin, nor a link preview, a nil scope, or a row that has its file",
         %{me: me} do
      image = hotlink_row(me, "https://example.com/pend-c.png")
      link = hotlink_row(me, "https://example.com/pend-page", "link", DocumentUploader)

      refute RemoteMedia.pending?(RemoteMedia.mark_pending(image, :public))
      refute RemoteMedia.pending?(RemoteMedia.mark_pending(image, nil))
      refute RemoteMedia.pending?(RemoteMedia.mark_pending(link, :direct))

      Config.put([RemoteMediaPresets, :preset], :all)
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(image, :public))

      stored = %{image | file: %{id: "x"}, path: "data/uploads/x.png"}
      refute RemoteMedia.pending?(RemoteMedia.mark_pending(stored, :direct))
    end

    test "not a row that carries the flag saying it stays a link, though the presets keep a copy",
         %{me: me} do
      Config.put([RemoteMediaPresets, :preset], :all)

      assert {:ok, flagged} =
               Files.save_url_as_media(
                 me,
                 "https://example.com/pend-flag.png",
                 %{
                   media_type: "image/png",
                   client_name: "https://example.com/pend-flag.png",
                   metadata: %{RemoteMedia.stays_link_key() => true}
                 },
                 ImageUploader
               )

      refute RemoteMedia.pending?(RemoteMedia.mark_pending(flagged, :public))

      # the same row without the flag is pending
      plain = hotlink_row(me, "https://example.com/pend-noflag.png")
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(plain, :public))
    end

    test "not a row made before the feature: its id sorts before the recorded cutoff", %{me: me} do
      image = hotlink_row(me, "https://example.com/pend-d.png")
      assert RemoteMedia.pending?(RemoteMedia.mark_pending(image, :direct))

      Process.put(
        [
          :bonfire_common,
          Bonfire.Common.Settings.IdCutoffs,
          :recorded,
          :remote_media_presets_since
        ],
        "7ZZZZZZZZZZZZZZZZZZZZZZZZZ"
      )

      refute RemoteMedia.pending?(RemoteMedia.mark_pending(image, :direct))
    end
  end

  describe "filling a hotlink row with its file" do
    import Bonfire.Files.RemoteTestServers
    require Repatch

    alias Bonfire.Files
    alias Bonfire.Files.{DocumentUploader, ImageUploader, Media, RemoteChecks}

    @png File.read!(Bonfire.Files.Simulation.icon_file().path)
    @pdf File.read!(Path.expand("fixtures/doc.pdf", __DIR__))
    @gps_pdf File.read!(Path.expand("fixtures/gps/gps.pdf", __DIR__))

    setup do
      use_real_http_adapter()
      me = fake_user!()
      on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)
      {:ok, me: me}
    end

    # the row an incoming attachment makes: a link to its origin, with what the attachment declared
    defp hotlink(me, url, attrs \\ %{}, module \\ ImageUploader) do
      attrs =
        Map.merge(
          %{
            media_type: "image/jpeg",
            client_name: url,
            metadata: %{"alt" => "a cat", "width" => 5, "source_type" => "activitypub"}
          },
          attrs
        )

      assert {:ok, %Media{file: nil} = row} = Files.save_url_as_media(me, url, attrs, module)
      row
    end

    defp reload(%{id: id}) do
      assert {:ok, row} = Media.one(id: id)
      row
    end

    defp hits(acc \\ 0) do
      receive do
        {:s, :hit} -> hits(acc + 1)
      after
        100 -> acc
      end
    end

    defp temp_files,
      do:
        System.tmp_dir!()
        |> File.ls!()
        |> Enum.filter(&String.starts_with?(&1, "bonfire_url_upload_"))

    test "the same row gets the file, with the type found in the bytes, and is found by its URL",
         %{me: me} do
      url = URI.to_string(static_server(:s, "image/png", @png))
      row = hotlink(me, url)
      count = Bonfire.Common.Config.repo().aggregate(Media, :count)

      assert {:ok, filled} = Files.cache_remote(row)
      assert hits() == 1

      assert filled.id == row.id
      assert Bonfire.Common.Config.repo().aggregate(Media, :count) == count

      filled = reload(filled)
      assert filled.file
      assert filled.path != url
      assert filled.size > 0
      # declared as a JPEG, the bytes are a PNG
      assert filled.media_type == "image/png"
      assert filled.metadata["module"] == "Elixir.Bonfire.Files.ImageUploader"
      assert filled.metadata["original_hash"]
      assert url in filled.metadata["urls"]
      assert filled.metadata["alt"] == "a cat"
      refute Bonfire.Common.Media.media_url(filled) == url

      assert {:ok, found} = Media.get_by_url(url, ImageUploader)
      assert found.id == row.id
    end

    test "two rows with the same bytes hold one stored file, and the image is prepared once", %{
      me: me
    } do
      pid = self()

      Repatch.patch(ImageUploader, :prepare, [mode: :local], fn args ->
        send(pid, :prepared)
        Repatch.real(ImageUploader.prepare(args))
      end)

      uri = static_server(:s, "image/png", @png)
      first = hotlink(me, URI.to_string(uri))
      second = hotlink(me, URI.to_string(%{uri | path: "/other.png"}))

      assert {:ok, _} = Files.cache_remote(first)
      assert {:ok, _} = Files.cache_remote(second)

      first = reload(first)
      second = reload(second)
      assert second.file.id == first.file.id
      refute second.metadata["original_hash"]
      assert_received :prepared
      refute_received :prepared
    end

    test "a URL whose row already holds another definition's file needs no job and no request, and comes back with that definition's versions added",
         %{me: me} do
      url = URI.to_string(static_server(:s, "image/png", @png))
      assert {:ok, _} = Files.cache_remote(hotlink(me, url))
      assert hits() == 1

      # the same attachment arrives again, as an icon
      assert {:ok, again} =
               Files.save_url_as_media(
                 me,
                 url,
                 %{media_type: "image/png", client_name: url},
                 Bonfire.Files.IconUploader
               )

      refute Bonfire.Files.RemoteMedia.needs_file?(again)
      assert Bonfire.Files.RemoteMedia.queue(again) == []
      assert is_map(reload(again).file.metadata["icon:default"])
      assert reload(again).metadata["module"] == "Elixir.Bonfire.Files.ImageUploader"
      assert hits() == 0
    end

    test "control: a row with no stored file is still a row that needs one", %{me: me} do
      url = URI.to_string(static_server(:s, "image/png", @png))
      row = hotlink(me, url)

      assert Bonfire.Files.RemoteMedia.needs_file?(row)
      assert hits() == 0
    end

    test "a refusal leaves the row as it was, and no temp file", %{me: me} do
      before = temp_files()

      # a PDF for an image row
      url = URI.to_string(static_server(:s, "application/pdf", @pdf))
      row = hotlink(me, url)
      assert {:error, %Bonfire.Fail{code: :file_type_not_allowed}} = Files.cache_remote(row)

      # a 404
      missing = URI.to_string(start(fn conn -> Plug.Conn.resp(conn, 404, "no") end))
      row_404 = hotlink(me, missing)
      assert {:error, _} = Files.cache_remote(row_404)

      for untouched <- [row, row_404] do
        assert reloaded = reload(untouched)
        assert reloaded.file == nil
        assert reloaded.path == untouched.path
        assert reloaded.metadata == untouched.metadata
      end

      assert temp_files() -- before == []
    end

    test "a declared size over the limit is refused before any request", %{me: me} do
      url = URI.to_string(static_server(:s, "image/png", @png))

      row =
        hotlink(me, url, %{
          metadata: %{"size" => RemoteChecks.max_file_size(ImageUploader) + 1}
        })

      assert {:error, %Bonfire.Fail{code: :file_too_large}} = Files.cache_remote(row)
      assert hits() == 0
      assert reload(row).file == nil
    end

    test "a row that has its file, has no http path, or has no definition makes no request", %{
      me: me
    } do
      url = URI.to_string(static_server(:s, "image/png", @png))
      row = hotlink(me, url)
      assert {:ok, _} = Files.cache_remote(row)
      assert hits() == 1

      assert {:ok, _} = Files.cache_remote(reload(row))

      assert {:error, _} =
               Files.cache_remote(
                 hotlink(me, url <> "?x=1", %{media_type: "link"}, DocumentUploader)
               )

      assert {:error, _} = Files.cache_remote(%{reload(row) | file: nil, path: "/data/x.png"})
      assert hits() == 0
    end

    if System.find_executable("exiftool") do
      test "a PDF with a location is stored: the location is not checked", %{me: me} do
        url = URI.to_string(static_server(:s, "application/pdf", @gps_pdf))
        row = hotlink(me, url, %{media_type: "application/pdf"}, DocumentUploader)

        assert {:ok, _} = Files.cache_remote(row)
        assert reload(row).file
      end
    end
  end
end
