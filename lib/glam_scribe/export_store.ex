defmodule GlamScribe.ExportStore do
  @moduledoc """
  Where bulk downloads (`GlamScribe.CollectionExports`) are kept, by key
  (`collection-<id>-<generation>.jsonl.gz`):

    * `GlamScribe.ExportStore.Local`: files in a directory
      (`:collection_exports_dir`), sent from disk. Dev, test, and any
      deployment without object storage.
    * `GlamScribe.ExportStore.S3`: an S3-compatible bucket (Tigris on Fly).
      `.jsonl.gz` downloads redirect to short-lived presigned URLs; every machine sees
      the same objects.

  Chosen at boot (`setup!/0`, from `GlamScribe.Application`): S3 when
  `BUCKET_NAME`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`,
  `AWS_ENDPOINT_URL_S3` and `AWS_REGION` are all set (read in prod by
  config/runtime.exs into `:export_s3_env`), local otherwise. Some but not
  all of them set is a configuration mistake: the app refuses to start.
  """

  @type key :: String.t()
  @type config :: keyword()

  @doc "Store the file at `path` under `key`. The caller removes `path` afterwards (if it still exists)."
  @callback put(config, key, path :: Path.t()) :: :ok | {:error, term}
  @doc "Remove `key`; a missing key is not an error."
  @callback delete(config, key) :: :ok | {:error, term}
  @doc "Whether `key` can be served (object storage trusts the database: no request)."
  @callback available?(config, key) :: boolean
  @doc "`{:file, path}` to send from disk, or `:remote` (served by `url/3` or `stream/2`)."
  @callback location(config, key) :: {:file, Path.t()} | :remote
  @doc "The stored bytes as an enumerable of chunks, read as it is consumed."
  @callback stream(config, key) :: {:ok, Enumerable.t()} | {:error, term}
  @doc "A short-lived URL for a GET of `key`, with S3 `response-*` overrides."
  @callback url(config, key, overrides :: [{String.t(), String.t()}]) :: String.t()

  @optional_callbacks url: 3

  @vars ~w(BUCKET_NAME AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_ENDPOINT_URL_S3 AWS_REGION)

  @doc "The environment variables that configure object storage."
  def vars, do: @vars

  @doc """
  The store for these environment values (name => value or nil):
  `{:ok, {GlamScribe.ExportStore.S3, config}}` when all are set,
  `{:ok, nil}` (local) when none is, `{:error, message}` otherwise.

      iex> GlamScribe.ExportStore.configure(%{})
      {:ok, nil}
      iex> {:error, message} = GlamScribe.ExportStore.configure(%{"BUCKET_NAME" => "b", "AWS_REGION" => ""})
      iex> message =~ "AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_ENDPOINT_URL_S3, AWS_REGION"
      true
  """
  def configure(env) do
    values = Map.new(@vars, &{&1, blank_to_nil(env[&1])})

    case Enum.filter(@vars, &is_nil(values[&1])) do
      [] ->
        {:ok,
         {GlamScribe.ExportStore.S3,
          bucket: values["BUCKET_NAME"],
          endpoint: String.trim_trailing(values["AWS_ENDPOINT_URL_S3"], "/"),
          region: values["AWS_REGION"],
          access_key_id: values["AWS_ACCESS_KEY_ID"],
          secret_access_key: values["AWS_SECRET_ACCESS_KEY"]}}

      @vars ->
        {:ok, nil}

      missing ->
        {:error,
         "object storage for bulk downloads is partly configured: " <>
           "#{Enum.join(missing, ", ")} missing. Set all of #{Enum.join(@vars, ", ")} " <>
           "to keep downloads in a bucket, or none of them to keep them on local disk."}
    end
  end

  defp blank_to_nil(v) when v in [nil, ""], do: nil
  defp blank_to_nil(v), do: v

  @doc """
  Choose the store from `:export_s3_env` (set by config/runtime.exs in
  prod): puts `:export_store` for S3, leaves it alone otherwise. Raises
  when object storage is only partly configured.
  """
  def setup! do
    case configure(Application.get_env(:glam_scribe, :export_s3_env, %{})) do
      {:ok, nil} -> :ok
      {:ok, store} -> Application.put_env(:glam_scribe, :export_store, store)
      {:error, message} -> raise ArgumentError, message
    end
  end

  @doc "The store in use: `{module, config}`."
  def impl do
    case Application.get_env(:glam_scribe, :export_store) do
      nil -> {GlamScribe.ExportStore.Local, []}
      {mod, config} -> {mod, config}
    end
  end

  def put(key, path), do: call(:put, [key, path])
  def delete(key), do: call(:delete, [key])
  def available?(key), do: call(:available?, [key])
  def location(key), do: call(:location, [key])
  def stream(key), do: call(:stream, [key])
  def url(key, overrides), do: call(:url, [key, overrides])

  defp call(fun, args) do
    {mod, config} = impl()
    apply(mod, fun, [config | args])
  end
end
