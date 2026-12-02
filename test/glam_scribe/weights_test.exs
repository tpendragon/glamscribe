defmodule GlamScribe.WeightsTest do
  # sets :gguf_dir app env
  use ExUnit.Case, async: false

  alias GlamScribe.Weights

  @body "fake gguf bytes"
  @sha :crypto.hash(:sha256, @body) |> Base.encode16(case: :lower)

  setup do
    dir = Path.join(System.tmp_dir!(), "gguf_test_#{System.unique_integer([:positive])}")
    Application.put_env(:glam_scribe, :gguf_dir, dir)

    on_exit(fn ->
      File.rm_rf(dir)
      Application.delete_env(:glam_scribe, :gguf_dir)
    end)

    entry = %{
      "repo" => "org/repo",
      "file" => "m.gguf",
      "sha256" => @sha,
      "size" => byte_size(@body),
      "group" => "m-q8"
    }

    %{dir: dir, entry: entry}
  end

  defp serve(body \\ @body) do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:get, conn.request_path})
      Plug.Conn.send_resp(conn, 200, body)
    end)

    [base_url: "http://hf.test", req_options: [plug: {Req.Test, __MODULE__}, retry: false]]
  end

  test "downloads, verifies and skips already-verified files", %{dir: dir, entry: e} do
    opts = serve()
    assert :ok = Weights.fetch([{"local.gguf", e}], opts)
    assert_received {:get, "/org/repo/resolve/main/m.gguf"}
    assert File.read!(Path.join(dir, "local.gguf")) == @body

    assert :ok = Weights.fetch([{"local.gguf", e}], opts)
    refute_received {:get, _}
  end

  test "checksum mismatch leaves nothing behind", %{dir: dir, entry: e} do
    opts = serve("tampered bytes!")

    assert {:error, [{"local.gguf", :checksum_mismatch}]} =
             Weights.fetch([{"local.gguf", e}], opts)

    assert File.ls!(dir) == []
  end

  test "HTTP and transport failures leave nothing behind", %{dir: dir, entry: e} do
    opts = serve()
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 404, "nope"))
    assert {:error, [{"local.gguf", {:http, 404}}]} = Weights.fetch([{"local.gguf", e}], opts)

    Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

    assert {:error, [{"local.gguf", %Req.TransportError{reason: :timeout}}]} =
             Weights.fetch([{"local.gguf", e}], opts)

    assert File.ls!(dir) == []
  end

  test "fetch/1: verified files need no download options", %{dir: dir, entry: e} do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "local.gguf"), @body)
    assert :ok = Weights.fetch([{"local.gguf", e}])
  end

  test "a placeholder symlink is replaced by the verified file", %{dir: dir, entry: e} do
    File.mkdir_p!(dir)
    target = Path.join(dir, "elsewhere")
    File.write!(target, @body)
    File.ln_s!(target, Path.join(dir, "local.gguf"))

    refute Weights.verified?(Path.join(dir, "local.gguf"), e)
    assert :ok = Weights.fetch([{"local.gguf", e}], serve())
    assert {:ok, %{type: :regular}} = File.lstat(Path.join(dir, "local.gguf"))
  end

  test "an entry with a dest lands at that path from the weights root", %{dir: dir, entry: e} do
    root = Path.join(dir, "repo")
    Application.put_env(:glam_scribe, :weights_root, root)
    on_exit(fn -> Application.delete_env(:glam_scribe, :weights_root) end)
    e = Map.merge(e, %{"dest" => "router/model", "group" => "page-models"})

    opts = serve()
    assert :ok = Weights.fetch([{"script_crops.onnx", e}], opts)
    assert_received {:get, "/org/repo/resolve/main/m.gguf"}
    assert File.read!(Path.join(root, "router/model/script_crops.onnx")) == @body
    refute File.exists?(Path.join(dir, "script_crops.onnx"))

    assert :ok = Weights.fetch([{"script_crops.onnx", e}], opts)
    refute_received {:get, _}
  end

  test "the manifest's page models: every file volunteers run, from one pinned Hub commit" do
    page = Weights.select(Weights.manifest(), ["page-models"])
    files = for {f, e} <- page, into: MapSet.new(), do: Path.join(e["dest"], f)

    # browsers fetch these from the Hub (worker.js PAGE_MODELS), the
    # command-line client the layout model (Client.ensure_models/1)
    for f <-
          ~w(router/model/labels.json router/model/router_uint8.onnx router/model/script_labels.json
             router/model/script_crops.onnx model_server/models/pp_doclayout_v3.onnx
             model_server/models/pp_doclayout_v3_fp16.onnx) do
      assert f in files, "#{f} missing from the page-models entries"
    end

    for {_, e} <- page, do: assert(e["repo"] == "tpendragon/ocr-runner-page-models")
    assert [rev] = page |> Enum.map(fn {_, e} -> e["revision"] end) |> Enum.uniq()
    assert rev =~ ~r/^[0-9a-f]{40}$/
  end

  test "url/2 uses an entry's pinned revision, else main", %{entry: e} do
    assert Weights.url(e, "http://hf.test") == "http://hf.test/org/repo/resolve/main/m.gguf"

    assert Weights.url(Map.put(e, "revision", "abc123")) ==
             "https://huggingface.co/org/repo/resolve/abc123/m.gguf"
  end

  test "entry/2 finds a manifest entry by local name, or raises" do
    assert Weights.entry("pp_doclayout_v3.onnx")["group"] == "page-models"
    assert_raise ArgumentError, ~r/no nope.onnx/, fn -> Weights.entry("nope.onnx") end
  end

  test "download_to/3 fetches an entry from its pinned revision to any path", %{
    dir: dir,
    entry: e
  } do
    path = Path.join(dir, "elsewhere/m.gguf")
    File.mkdir_p!(Path.dirname(path))
    opts = serve()

    assert :ok = Weights.download_to(path, Map.put(e, "revision", "r1"), opts)
    assert_received {:get, "/org/repo/resolve/r1/m.gguf"}
    assert File.read!(path) == @body
  end

  test "select/2 matches presets and their shared projectors" do
    entries = [
      {"a.gguf", %{"group" => "chandra2-q8"}},
      {"b.gguf", %{"group" => "chandra2-q4"}},
      {"p.gguf", %{"group" => "chandra2"}},
      {"g.gguf", %{"group" => "glm-ocr"}}
    ]

    assert Weights.select(entries, ["chandra2-q8"]) |> Enum.map(&elem(&1, 0)) == [
             "a.gguf",
             "p.gguf"
           ]

    assert Weights.select(entries, ["glm-ocr"]) |> Enum.map(&elem(&1, 0)) == ["g.gguf"]
    assert Weights.select(entries, []) == entries
  end

  test "the shipped manifest covers every file native/llama/models.ini references" do
    ini = File.read!(Path.expand("../../native/llama/models.ini", __DIR__))
    files = Weights.manifest() |> Enum.map(&elem(&1, 0)) |> MapSet.new()

    for [_, f] <- Regex.scan(~r/^(?:model|mmproj) = native\/gguf\/(\S+)$/m, ini) do
      assert f in files, "#{f} missing from native/llama/weights.json"
    end

    for {_, e} <- Weights.manifest() do
      assert e["sha256"] =~ ~r/^[0-9a-f]{64}$/
      assert is_integer(e["size"])
    end
  end
end
