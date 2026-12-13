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
    case run_once(command, args, opts) do
      # the tool exited while ExCmd was still talking to it, and the real status is lost, so run it once more
      :epipe ->
        case run_once(command, args, opts) do
          :epipe -> {:error, :epipe}
          other -> other
        end

      other ->
        other
    end
  end

  defp run_once(command, args, opts) do
    task = Task.async(fn -> collect(command, args) end)

    case Task.yield(task, opts[:timeout] || @default_timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, status}} when is_binary(output) ->
        Entrepot.Runner.result(output, status, opts)

      {:ok, :epipe} ->
        :epipe

      {:ok, {:error, _} = error} ->
        error

      # the task crashed, or was killed
      {:exit, reason} ->
        exit(reason)

      nil ->
        {:error, :timeout}
    end
  end

  # `ExCmd.stream/2` gives the output in chunks, then `{:exit, {:status, code}}` as the last element
  defp collect(command, args) do
    [command | args]
    |> ExCmd.stream(stderr: :redirect_to_stdout)
    |> Enum.reduce({[], nil}, fn
      {:exit, {:status, status}}, {output, _} -> {output, status}
      {:error, :epipe}, {output, _} -> {output, :epipe}
      # anything else that is not output is an unknown exit state
      other, {output, _} when not is_binary(other) -> {output, {:unexpected, other}}
      chunk, {output, status} -> {[output | chunk], status}
    end)
    |> case do
      {_output, :epipe} -> :epipe
      {_output, {:unexpected, other}} -> {:error, {:unexpected_exit_state, other}}
      # the stream ended with no exit state
      {_output, nil} -> {:error, {:unexpected_exit_state, nil}}
      {output, status} -> {IO.iodata_to_binary(output), status}
    end
  rescue
    # an argument the OS can't take (eg. the bytes of an image where a path is expected) makes ExCmd raise before the command starts: the task is linked to the caller, so it gives an error rather than crashing the caller
    e in [ArgumentError, UnicodeConversionError] ->
      {:error, {:invalid_args, Exception.message(e)}}
  end
end
