defmodule GlamScribe.ExportStore.Local do
  @moduledoc """
  Bulk downloads as files in `GlamScribe.CollectionExports.dir/0`, sent
  from disk (`GlamScribeWeb.FileResponse`). One machine's disk: for dev,
  test and single-machine deployments.
  """
  @behaviour GlamScribe.ExportStore

  alias GlamScribe.CollectionExports

  defp path(key), do: Path.join(CollectionExports.dir(), Path.basename(key))

  @impl true
  # the generation's scratch file is in the same directory: a rename
  def put(_config, key, path), do: File.rename(path, path(key))

  @impl true
  def delete(_config, key) do
    case File.rm(path(key)) do
      {:error, :enoent} -> :ok
      other -> other
    end
  end

  @impl true
  def available?(_config, key), do: File.regular?(path(key))

  @impl true
  def location(_config, key), do: {:file, path(key)}

  @chunk 64 * 1024

  @impl true
  def stream(_config, key) do
    path = path(key)

    if File.regular?(path),
      do: {:ok, File.stream!(path, @chunk)},
      else: {:error, :enoent}
  end
end
