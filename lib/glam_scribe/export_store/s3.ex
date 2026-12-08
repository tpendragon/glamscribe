defmodule GlamScribe.ExportStore.S3 do
  @moduledoc """
  Bulk downloads in an S3-compatible bucket (Tigris on Fly), as objects
  `exports/<key>`, addressed path-style: `<endpoint>/<bucket>/exports/<key>`.

    * upload: one `PUT`, the file streamed from disk with an explicit
      `Content-Length` and `x-amz-content-sha256: UNSIGNED-PAYLOAD` (Req's
      SigV4 step signs streamed bodies that way), `Content-Type:
      application/gzip`. A single PUT takes objects up to 5 GB, far more
      than any export.
    * download: a presigned `GET` URL (SigV4 query parameters, valid
      `:expires` seconds, default 600) with `response-*` overrides for the
      headers the client should see; or the object read through the app
      (`stream/2`, signed GET streamed as it arrives) for clients that
      can't take gzip.
    * `DELETE` for superseded generations.

  Config (`GlamScribe.ExportStore.configure/1`): `:bucket`, `:endpoint`,
  `:region`, `:access_key_id`, `:secret_access_key`, optional `:expires`.
  Requests go through `GlamScribe.HTTP` (stubbed in tests).
  """
  @behaviour GlamScribe.ExportStore

  @prefix "exports/"

  @doc "The object's URL (unsigned)."
  def object_url(config, key),
    do: "#{config[:endpoint]}/#{config[:bucket]}/#{@prefix}#{key}"

  defp req(config, opts) do
    GlamScribe.HTTP.new(
      [
        aws_sigv4: [
          access_key_id: config[:access_key_id],
          secret_access_key: config[:secret_access_key],
          region: config[:region],
          service: :s3
        ],
        url: object_url(config, opts[:key]),
        decode_body: false,
        receive_timeout: 60_000
      ] ++ Keyword.delete(opts, :key)
    )
  end

  @chunk 256 * 1024

  @impl true
  def put(config, key, path) do
    size = File.stat!(path).size

    config
    |> req(
      key: key,
      method: :put,
      headers: [{"content-type", "application/gzip"}, {"content-length", to_string(size)}],
      body: File.stream!(path, @chunk)
    )
    |> Req.request()
    |> result([200])
  end

  @impl true
  def delete(config, key) do
    config |> req(key: key, method: :delete) |> Req.request() |> result([200, 204, 404])
  end

  defp result({:ok, %{status: status}}, ok) when is_integer(status) do
    if status in ok, do: :ok, else: {:error, {:status, status}}
  end

  defp result({:error, e}, _ok), do: {:error, e}

  @impl true
  # the database says the object is there; asking the bucket would cost a
  # request per download
  def available?(_config, _key), do: true

  @impl true
  def location(_config, _key), do: :remote

  @impl true
  def stream(config, key) do
    case config
         |> req(key: key, method: :get, into: :self, raw: true, compressed: false)
         |> Req.request() do
      {:ok, %{status: 200} = resp} ->
        {:ok, resp.body}

      {:ok, resp} ->
        Req.cancel_async_response(resp)
        {:error, {:status, resp.status}}

      {:error, e} ->
        {:error, e}
    end
  end

  @impl true
  def url(config, key, overrides) do
    [
      access_key_id: config[:access_key_id],
      secret_access_key: config[:secret_access_key],
      region: config[:region],
      service: "s3",
      datetime: DateTime.utc_now(),
      method: :get,
      url: object_url(config, key),
      expires: Keyword.get(config, :expires, 600),
      query: overrides
    ]
    |> Req.Utils.aws_sigv4_url()
    |> URI.to_string()
  end
end
