defmodule OcrRunner.Weights do
  @moduledoc """
  Downloads the model files listed in `llama/weights.json`, verifying each
  file's SHA-256 (pinned in the manifest). GGUF weights for `bin/llama` land
  in `gguf/`; an entry with a `"dest"` (a path from the repo root) lands
  there instead: the page models the coordinator serves to its workers
  (`router/model/`, `model_server/models/`, group `page-models`).

  Files that already exist with the right size and hash are skipped;
  downloads go to a `.part` file and are renamed only after verification.
  """

  require Logger

  @root Path.expand("../..", __DIR__)

  def manifest_path, do: Path.join(@root, "llama/weights.json")
  def dir, do: Application.get_env(:ocr_runner, :gguf_dir, Path.join(@root, "gguf"))
  def root, do: Application.get_env(:ocr_runner, :weights_root, @root)

  @doc "Where a manifest entry's file lives locally."
  def path(file, %{"dest" => dest}) when is_binary(dest), do: Path.join([root(), dest, file])
  def path(file, _e), do: Path.join(dir(), file)

  @doc "Manifest entries as `{local_name, %{repo, file, sha256, size, group[, dest]}}`."
  def manifest(path \\ manifest_path()) do
    path
    |> File.read!()
    |> Jason.decode!()
    |> Map.delete("_comment")
    |> Enum.sort()
  end

  @doc """
  Select entries by preset/group name prefix (e.g. "chandra2-q8" also pulls
  the shared "chandra2" projector). No names = everything.
  """
  def select(entries, []), do: entries

  def select(entries, names) do
    Enum.filter(entries, fn {_file, e} ->
      Enum.any?(names, fn n -> e["group"] == n or String.starts_with?(n, e["group"] <> "-") end)
    end)
  end

  @doc "Ensure `entries` are present and verified. Returns `:ok` or `{:error, [{file, reason}]}`."
  def fetch(entries, opts \\ []) do
    entries
    |> Enum.map(fn {file, e} -> {file, ensure(file, e, opts)} end)
    |> Enum.flat_map(fn
      {_, :ok} -> []
      {file, {:error, r}} -> [{file, r}]
    end)
    |> case do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp ensure(file, e, opts) do
    path = path(file, e)
    File.mkdir_p!(Path.dirname(path))

    if verified?(path, e) do
      Logger.info("weights: #{file} ok")
      :ok
    else
      download(path, e, opts)
    end
  end

  @doc "True if `path` is a regular file (not a symlink) with the expected size and hash."
  def verified?(path, e) do
    case File.lstat(path) do
      {:ok, %{type: :regular, size: size}} -> size == e["size"] and sha256(path) == e["sha256"]
      _ -> false
    end
  end

  def sha256(path) do
    path
    |> File.stream!(2_097_152)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  defp download(path, e, opts) do
    url =
      Keyword.get(opts, :base_url, "https://huggingface.co") <>
        "/#{e["repo"]}/resolve/main/#{e["file"]}"

    part = path <> ".part"
    File.rm(part)
    Logger.info("weights: downloading #{e["file"]} (#{div(e["size"], 1_000_000)} MB)")

    result =
      [url: url, into: File.stream!(part), receive_timeout: 600_000, retry: :transient]
      |> OcrRunner.HTTP.new(Keyword.get(opts, :req_options, []))
      |> Req.get()

    case result do
      {:ok, %{status: 200}} ->
        if verified?(part, e) do
          # replaces a placeholder symlink, if any
          File.rm(path)
          File.rename!(part, path)
          :ok
        else
          File.rm(part)
          {:error, :checksum_mismatch}
        end

      {:ok, %{status: s}} ->
        File.rm(part)
        {:error, {:http, s}}

      {:error, r} ->
        File.rm(part)
        {:error, r}
    end
  end
end
