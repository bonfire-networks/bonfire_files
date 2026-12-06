defmodule Bonfire.Files.ExCmdRunner do
  @moduledoc """
  The `Entrepot.Runner` of Bonfire. It runs a command with `ExCmd`, in a task, with standard error merged into standard output.

  Past the `timeout` the task is killed, and `ExCmd` then kills the operating system process of the command (with SIGKILL after 1 second), so a tool such as `ffmpeg` does not keep running. It kills the process of the command itself, not the processes that the command started.

  It is set as the runner of Entrepot in the config of this extension.
  """
  @behaviour Entrepot.Runner

  @default_timeout to_timeout(second: 15)

  @impl true
  def run(command, args, opts \\ []) do
    task = Task.async(fn -> collect(command, args) end)

    case Task.yield(task, opts[:timeout] || @default_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, status}} -> Entrepot.Runner.result(output, status, opts)
      # the task crashed, or was killed
      {:exit, reason} -> exit(reason)
      nil -> {:error, :timeout}
    end
  end

  # `ExCmd.stream/2` gives the output in chunks, then `{:exit, {:status, code}}` as the last element
  defp collect(command, args) do
    {output, status} =
      [command | args]
      |> ExCmd.stream(stderr: :redirect_to_stdout)
      |> Enum.reduce({[], nil}, fn
        {:exit, {:status, status}}, {output, _} -> {output, status}
        chunk, {output, status} -> {[output | chunk], status}
      end)

    {IO.iodata_to_binary(output), status}
  end
end
