defmodule Bonfire.Files.Prepare do
  # validates a file and makes the versions of its definition (`Entrepot.Versions.process/3`)
  alias Entrepot.LocalFile

  use Arrows
  import Untangle
  alias Bonfire.Common.Utils
  use Bonfire.Common.Config

  defmacro __using__(_) do
    quote do
      def prepare(args), do: Bonfire.Files.Prepare.prepare(__MODULE__, args)
    end
  end

  def prepare(definition, {file, scope}) when is_binary(file) or is_map(file) do
    do_prepare(definition, {new_file(file), scope})
  end

  def prepare(definition, filepath) when is_binary(filepath) or is_map(filepath) do
    prepare(definition, {filepath, nil})
  end

  #
  # Private
  #

  defp new_file(file) do
    case LocalFile.new(file) do
      {:ok, local_file} -> local_file
      error -> error
    end
  end

  defp do_prepare(_definition, {error = {:error, _msg}, _scope}), do: error

  defp do_prepare(definition, {%LocalFile{} = file, scope}) do
    case definition.validate({file, scope}) do
      result when result == true or result == :ok ->
        versions =
          with {:ok, versions} <- put_versions(definition, {file, scope}) do
            {:ok, Bonfire.Files.MaxVersion.add(definition, versions, file, scope)}
          end

        cleanup!(file)
        versions

      {:error, message} ->
        error(message)

      _ ->
        error(:invalid_file)
    end
  end

  defp put_versions(definition, {file, scope}) do
    timeout = version_timeout(definition)

    definition.versions()
    |> Entrepot.Versions.process(file,
      transform: fn version, file -> definition.transform(version, {file, scope}) end,
      tool_available?: &Bonfire.Files.MediaEdit.tool_available?/1,
      async: definition.async(),
      timeout: timeout,
      file_name: fn version, file -> definition.filename(version, {file, scope}) end,
      # the transforms read settings and config put in the calling process
      spawn: &Utils.apply_task(:async, &1)
    )
    |> case do
      {:ok, versions} ->
        {:ok, %Bonfire.Files.Versions{files: versions}}

      # `[{version, reason}]`, which `Bonfire.Files.upload/5` turns into a refusal. A timeout carries the limit it ran past, for the log
      {:error, errors} ->
        errors
        |> Enum.map(fn
          {version, reason} when reason in [:timeout, {:error, :timeout}] ->
            {version, {:timeout, timeout}}

          other ->
            other
        end)
        |> error()
    end
  end

  @doc "The time one version of this definition may take, in milliseconds: its own `transform_timeout/0`, or the `:version_timeout` config."
  def version_timeout(definition) do
    # the runner set in the config (`Bonfire.Files.ExCmdRunner`) kills a command that runs past this
    Utils.maybe_apply(definition, :transform_timeout, [],
      fallback_fun: fn -> Config.get([:bonfire_files, :version_timeout], 15_000) end
    )
  end

  defp cleanup!(file) do
    # If we were working with binary data or a remote file, a tempfile was
    # created that we need to clean up.
    if file.is_tempfile? do
      Elixir.File.rm!(file.path)
    end
  end
end
