# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Files.ExCmdRunnerTest do
  @moduledoc "`Bonfire.Files.ExCmdRunner` runs a command for `Entrepot.Transform`, and stops its operating system process when it runs past the timeout."
  use ExUnit.Case, async: true
  @moduletag :backend

  alias Bonfire.Files.ExCmdRunner

  test "implements the runner behaviour" do
    assert Entrepot.Runner in (ExCmdRunner.module_info(:attributes)[:behaviour] || [])
  end

  test "gives the output of a command that exits with 0, standard error included" do
    assert {:ok, output} = ExCmdRunner.run("sh", ["-c", "echo out; echo err >&2"], timeout: 5_000)
    assert output =~ "out"
    assert output =~ "err"
  end

  test "gives the status and the last error_lines lines of the output" do
    script = "for i in 1 2 3 4 5; do echo line$i; done; exit 3"

    assert {:error, {:exit_status, 3, "line4\nline5"}} =
             ExCmdRunner.run("sh", ["-c", script], timeout: 5_000, error_lines: 2)
  end

  # the bytes of a PNG (not valid text) where a path is expected: the caller gets an error, and is not crashed through its link to the task
  test "an argument that is not valid text gives an error rather than crashing the caller" do
    assert {:error, {:invalid_args, _}} =
             ExCmdRunner.run("echo", [<<137, 80, 78, 71, 13, 10, 26, 10, 0, 255>>],
               timeout: 5_000
             )
  end

  test "keeps 10 lines by default" do
    script = "for i in $(seq 1 15); do echo line$i; done; exit 1"

    assert {:error, {:exit_status, 1, output}} =
             ExCmdRunner.run("sh", ["-c", script], timeout: 5_000)

    assert String.split(output, "\n") == Enum.map(6..15, &"line#{&1}")
  end

  test "past the timeout it gives :timeout and the operating system process is gone" do
    assert {:error, :timeout} = ExCmdRunner.run("sleep", ["31.4159"], timeout: 200)

    assert wait_until_gone("sleep 31.4159", 2_000),
           "the sleep process is still running after the timeout"
  end

  describe "when ExCmd ends the stream with {:error, :epipe}" do
    test "it runs the command again and gives the output of the second run" do
      calls = patch_stream([{:error, :epipe}, {:exit, {:status, 0}}])

      assert {:ok, "out\n"} = ExCmdRunner.run("any", [], timeout: 5_000)
      assert Agent.get(calls, & &1) == 2
    end

    test "a second :epipe is an error result, not a crash" do
      calls = patch_stream([{:error, :epipe}])

      assert {:error, :epipe} = ExCmdRunner.run("any", [], timeout: 5_000)
      assert Agent.get(calls, & &1) == 2
    end

    test "an unknown last element is an error, never output, and is not retried" do
      calls = patch_stream([:weird])

      assert {:error, {:unexpected_exit_state, :weird}} =
               ExCmdRunner.run("any", [], timeout: 5_000)

      assert Agent.get(calls, & &1) == 1
    end
  end

  # shared mode: the runner's task finds the patch through its $callers
  defp patch_stream(last_elements) do
    {:ok, calls} = Agent.start_link(fn -> 0 end)

    Repatch.patch(ExCmd, :stream, [mode: :shared], fn _cmd, _opts ->
      n = Agent.get_and_update(calls, &{&1, &1 + 1})
      ["out\n", Enum.at(last_elements, n, List.last(last_elements))]
    end)

    calls
  end

  defp wait_until_gone(pattern, left) do
    case System.cmd("pgrep", ["-f", pattern]) do
      {_, 1} ->
        true

      _ when left <= 0 ->
        System.cmd("pkill", ["-9", "-f", pattern])
        false

      _ ->
        Process.sleep(100)
        wait_until_gone(pattern, left - 100)
    end
  end
end
