# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.RemoteMediaWorkerTest do
  @moduledoc """
  The job that stores the file of one remote attachment on its row: what it does, what it leaves alone, and its queue, attempts and timeout.
  """
  use Bonfire.DataCase, async: false
  @moduletag :backend

  use Oban.Testing, repo: Bonfire.Common.Repo

  import Bonfire.Files.RemoteTestServers

  alias Bonfire.Files
  alias Bonfire.Files.{ImageUploader, Media, RemoteMediaWorker, UriFetcher}

  @png File.read!(Bonfire.Files.Simulation.icon_file().path)
  @pdf File.read!(Path.expand("fixtures/doc.pdf", __DIR__))

  setup do
    use_real_http_adapter()
    me = fake_user!()
    on_exit(fn -> File.rm_rf!("data/uploads/#{me.id}") end)
    {:ok, me: me}
  end

  defp hotlink(me, url, media_type \\ "image/png", module \\ ImageUploader) do
    assert {:ok, row} =
             Files.save_url_as_media(
               me,
               url,
               %{media_type: media_type, client_name: url, metadata: %{"alt" => "x"}},
               module
             )

    row
  end

  defp hits(acc \\ 0) do
    receive do
      {:s, :hit} -> hits(acc + 1)
    after
      100 -> acc
    end
  end

  test "the job fills the row of a hotlink", %{me: me} do
    row = hotlink(me, URI.to_string(static_server(:s, "image/png", @png)))

    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => row.id})

    assert hits() == 1
    assert {:ok, %Media{file: %Entrepot.Locator{}}} = Media.one(id: row.id)
  end

  test "a `user_id` in the args changes neither what the job does nor its timeout", %{me: me} do
    row = hotlink(me, URI.to_string(static_server(:s, "image/png", @png)))

    assert RemoteMediaWorker.timeout(%Oban.Job{
             args: %{"media_id" => row.id, "user_id" => me.id}
           }) ==
             RemoteMediaWorker.timeout(%Oban.Job{args: %{"media_id" => row.id}})

    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => row.id, "user_id" => me.id})

    assert hits() == 1
    assert {:ok, %Media{file: %Entrepot.Locator{}}} = Media.one(id: row.id)
  end

  test "a refusal cancels the job and leaves the row a hotlink", %{me: me} do
    row = hotlink(me, URI.to_string(static_server(:s, "application/pdf", @pdf)))

    assert {:cancel, _} = perform_job(RemoteMediaWorker, %{"media_id" => row.id})

    assert {:ok, %Media{file: nil, path: path}} = Media.one(id: row.id)
    assert path == row.path
  end

  test "a row that has its file, a row that is gone and a link make no request", %{me: me} do
    uri = static_server(:s, "image/png", @png)
    row = hotlink(me, URI.to_string(uri))
    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => row.id})
    assert hits() == 1

    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => row.id})
    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => Needle.UID.generate(Media)})

    link =
      hotlink(me, URI.to_string(%{uri | path: "/link"}), "link", Files.DocumentUploader)

    assert :ok = perform_job(RemoteMediaWorker, %{"media_id" => link.id})
    assert hits() == 0
  end

  test "its queue and attempts" do
    job = RemoteMediaWorker.new(%{"media_id" => "x"})

    assert job.changes.queue == "remote_media"
    assert job.changes.max_attempts == 1

    assert Application.get_env(:bonfire, Oban)[:queues][:remote_media] == 1
  end

  defp job_for(row), do: %Oban.Job{args: %{"media_id" => row.id}}

  test "the timeout of an image row is its fetch deadline, its version and its store time", %{
    me: me
  } do
    row = hotlink(me, "http://example.com/a.png")
    max = ImageUploader.max_file_size()
    rate = Bonfire.Common.Config.get([:bonfire_files, :remote_media_min_store_rate])

    assert RemoteMediaWorker.timeout(job_for(row)) ==
             UriFetcher.deadline(max) +
               length(ImageUploader.versions()) *
                 Bonfire.Files.Prepare.version_timeout(ImageUploader) +
               ceil(max * 1_000 / rate)
  end

  test "a video row's timeout is larger than an image row's", %{me: me} do
    image = hotlink(me, "http://example.com/a.png")
    video = hotlink(me, "http://example.com/a.mp4", "video/mp4", Files.VideoUploader)

    assert RemoteMediaWorker.timeout(job_for(video)) > RemoteMediaWorker.timeout(job_for(image))
  end

  test "a job whose row is gone gets the longest timeout of all definitions", %{me: me} do
    gone = %Oban.Job{args: %{"media_id" => Needle.UID.generate(Media)}}
    video = hotlink(me, "http://example.com/a.mp4", "video/mp4", Files.VideoUploader)
    image = hotlink(me, "http://example.com/a.png")
    document = hotlink(me, "http://example.com/a.pdf", "application/pdf", Files.DocumentUploader)

    longest = RemoteMediaWorker.timeout(gone)

    for row <- [image, video, document] do
      assert longest >= RemoteMediaWorker.timeout(job_for(row))
    end

    assert longest >= UriFetcher.longest_deadline()
  end

  test "the flat margin config is gone from every copy" do
    assert Bonfire.Common.Config.get([:bonfire_files, :remote_media_job_margin]) == nil

    for path <- [
          "../../config/bonfire_files.exs",
          "config/bonfire_files.exs",
          "../ember/config/bonfire_files.exs"
        ] do
      refute File.read!(Path.expand(path, __DIR__ |> Path.dirname())) =~ "remote_media_job_margin"
    end
  end
end
