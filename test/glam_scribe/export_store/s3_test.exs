defmodule GlamScribe.ExportStore.S3Test do
  @moduledoc "The S3 store's requests, against a stubbed bucket (`GlamScribe.S3Stub`)."
  # app env (the store): not async
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub

  alias GlamScribe.{ExportStore, S3Stub}
  alias GlamScribe.ExportStore.S3

  setup do
    path = Path.join(System.tmp_dir!(), "s3_put_#{System.unique_integer([:positive])}.tmp")
    # several upload chunks' worth
    data = :crypto.strong_rand_bytes(600_000)
    File.write!(path, data)
    on_exit(fn -> File.rm(path) end)
    %{path: path, data: data}
  end

  defp credential_scope do
    date = Date.utc_today() |> Date.to_iso8601(:basic)
    "AKIDEXAMPLE/#{date}/auto/s3/aws4_request"
  end

  test "put: one signed PUT, the file streamed with its length, unsigned payload", %{
    path: path,
    data: data
  } do
    bucket = S3Stub.start()
    assert ExportStore.put("collection-1-g.jsonl.gz", path) == :ok

    assert [put] = S3Stub.requests(bucket)
    assert put.method == "PUT"
    assert put.path == "/downloads/exports/collection-1-g.jsonl.gz"
    assert put.body == data
    assert put.headers["content-length"] == "600000"
    assert put.headers["content-type"] == "application/gzip"
    assert put.headers["x-amz-content-sha256"] == "UNSIGNED-PAYLOAD"
    assert put.headers["x-amz-date"] =~ ~r/^\d{8}T\d{6}Z$/
    assert put.headers["host"] == "storage.example"

    assert put.headers["authorization"] =~
             ~r"^AWS4-HMAC-SHA256 Credential=#{Regex.escape(credential_scope())},SignedHeaders=content-length;content-type;host;x-amz-content-sha256;x-amz-date,Signature=[0-9a-f]{64}$"

    assert S3Stub.objects(bucket) == %{"exports/collection-1-g.jsonl.gz" => data}
    assert S3.object_url(S3Stub.config(), "k") == "https://storage.example/downloads/exports/k"
  end

  test "put and delete report failures", %{path: path} do
    S3Stub.start(fail: %{"PUT" => 403, "DELETE" => 500})
    assert ExportStore.put("k", path) == {:error, {:status, 403}}
    assert ExportStore.delete("k") == {:error, {:status, 500}}

    GlamScribe.HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))

    assert {:error, %Req.TransportError{reason: :econnrefused}} = ExportStore.put("k", path)
    assert {:error, %Req.TransportError{}} = ExportStore.delete("k")
    assert {:error, %Req.TransportError{}} = ExportStore.stream("k")
  end

  test "delete: a signed DELETE; a missing object is fine" do
    bucket = S3Stub.start()
    S3Stub.put_object(bucket, "old", "x")
    assert ExportStore.delete("old") == :ok
    assert S3Stub.objects(bucket) == %{}

    assert [delete] = S3Stub.requests(bucket)
    assert delete.method == "DELETE"
    assert delete.path == "/downloads/exports/old"
    assert delete.headers["authorization"] =~ "Credential=#{credential_scope()}"

    GlamScribe.HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, ""))
    assert ExportStore.delete("old") == :ok
  end

  test "stream: a signed GET read as it arrives; errors before any byte is sent" do
    bucket = S3Stub.start()
    data = :crypto.strong_rand_bytes(1_000)
    S3Stub.put_object(bucket, "k", data)

    assert {:ok, chunks} = ExportStore.stream("k")
    pieces = Enum.to_list(chunks)
    assert length(pieces) > 1
    assert IO.iodata_to_binary(pieces) == data

    assert [get] = S3Stub.requests(bucket)
    assert get.method == "GET" and get.path == "/downloads/exports/k"
    assert get.headers["authorization"] =~ "Credential=#{credential_scope()}"
    # the body digest of an empty GET
    assert get.headers["x-amz-content-sha256"] ==
             "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

    assert ExportStore.stream("missing") == {:error, {:status, 404}}
  end

  test "available?: the database is trusted, no request" do
    bucket = S3Stub.start()
    assert ExportStore.available?("anything")
    assert ExportStore.location("anything") == :remote
    assert S3Stub.requests(bucket) == []
  end

  test "url: a presigned GET with the response overrides, ten minutes" do
    S3Stub.start()

    url =
      ExportStore.url("collection-1-g.jsonl.gz", [
        {"response-content-disposition", ~s(attachment; filename="a b.jsonl")},
        {"response-content-encoding", "gzip"}
      ])

    uri = URI.parse(url)

    assert "#{uri.scheme}://#{uri.host}#{uri.path}" ==
             "https://storage.example/downloads/exports/collection-1-g.jsonl.gz"

    query = URI.decode_query(uri.query)
    assert query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256"
    assert query["X-Amz-Credential"] == credential_scope()
    assert query["X-Amz-Expires"] == "600"
    assert query["X-Amz-SignedHeaders"] == "host"
    assert query["X-Amz-Date"] =~ ~r/^\d{8}T\d{6}Z$/
    assert query["X-Amz-Signature"] =~ ~r/^[0-9a-f]{64}$/
    assert query["response-content-disposition"] == ~s(attachment; filename="a b.jsonl")
    assert query["response-content-encoding"] == "gzip"
    # spaces as %20 (signed that way), never +
    assert uri.query =~ "attachment%3B%20filename%3D%22a%20b.jsonl%22"
    refute url =~ "not-a-real-secret"

    # the expiry is configurable
    assert S3.url(Keyword.put(S3Stub.config(), :expires, 60), "k", []) =~ "X-Amz-Expires=60&"
  end
end
