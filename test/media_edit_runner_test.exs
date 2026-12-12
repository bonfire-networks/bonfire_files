# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.MediaEditRunnerTest do
  @moduledoc "The tools `MediaEdit` starts run through the configured runner, so one that runs past its timeout leaves no operating system process behind."
  use ExUnit.Case, async: false
  @moduletag :backend

  alias Bonfire.Files.MediaEdit

  @sleep "31.4161"

  setup do
    dir = Path.join(System.tmp_dir!(), "media_edit_runner_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    fake = Path.join(dir, "fake_vips")
    # the marker shows the fake tool was started
    File.write!(fake, "#!/bin/sh\ntouch \"#{dir}/started\"\nexec sleep #{@sleep}\n")
    File.chmod!(fake, 0o755)

    Process.put([:bonfire_files, :choose_executable, "convert"], false)
    Process.put([:bonfire_files, :choose_executable, "vips"], fake)
    Process.put([:bonfire_files, :version_timeout], 300)

    on_exit(fn ->
      System.cmd("pkill", ["-9", "-f", "sleep #{@sleep}"])
      File.rm_rf(dir)
    end)

    {:ok, dir: dir}
  end

  test "blur with vips stops a tool that runs past the timeout, and gives no output path", %{
    dir: dir
  } do
    out = Path.join(dir, "out.jpg")
    refute MediaEdit.blur(Path.join(dir, "in.jpg"), out) == out
    assert File.exists?(Path.join(dir, "started")), "the forced tool was not the one run"

    assert wait_until_gone("sleep #{@sleep}", 2_500),
           "the tool process is still running after the timeout"
  end

  # a tool that reads its input could wait on a prompt (eg. "Overwrite? [y/N]") until the timeout
  test "ffmpeg is told not to read its input when it takes a video's poster frame" do
    Process.put([:bonfire_files, :choose_executable, "ffmpeg"], true)

    assert {:ffmpeg, args, "jpg"} = MediaEdit.thumbnail_video("clip.mp4", "644x362", [])
    assert "-nostdin" in args.("in.mp4", "out.jpg")
  end

  defp wait_until_gone(pattern, left) do
    case System.cmd("pgrep", ["-f", pattern]) do
      {_, 1} ->
        true

      _ when left <= 0 ->
        false

      _ ->
        Process.sleep(100)
        wait_until_gone(pattern, left - 100)
    end
  end
end
