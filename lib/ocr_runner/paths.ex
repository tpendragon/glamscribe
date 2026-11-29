defmodule OcrRunner.Paths do
  @moduledoc """
  Where the app's on-disk data lives: the page models (`router/model/`,
  `model_server/models/`), the eval set (`evals/`), the eval routing key
  (`router/data/eval_key.json`) and the volunteer browser worker
  (`browser_worker/`).

  `config :ocr_runner, :data_root` picks the root these relative paths hang
  from:

    * `:source` (default): the source tree, for dev and test.
    * `:priv`: `priv/data` inside the built app, resolved with
      `Application.app_dir/2` so it works wherever a release is unpacked.
      The Docker image fills it at build time (see `Dockerfile`).
    * a directory path.
  """

  @source_root Path.expand("../..", __DIR__)

  def source_root, do: @source_root

  @doc "The data root for `data_root` (defaults to the configured one)."
  def root(data_root \\ configured())
  def root(:source), do: @source_root
  def root(:priv), do: Application.app_dir(:ocr_runner, "priv/data")
  def root(dir) when is_binary(dir), do: dir

  @doc "`rel` (a path such as `\"router/model\"`) under the data root."
  def path(rel, data_root \\ configured()), do: Path.join(root(data_root), rel)

  @doc """
  A `Plug.Static` `:from` for `rel`. For `:priv` it is `{:ocr_runner, path}`,
  which Plug resolves against the app directory at request time, so an
  endpoint compiled in a builder still finds the files in the release.
  """
  def static_from(rel, data_root \\ configured())
  def static_from(rel, :priv), do: {:ocr_runner, Path.join("priv/data", rel)}
  def static_from(rel, data_root), do: path(rel, data_root)

  defp configured, do: Application.get_env(:ocr_runner, :data_root, :source)
end
