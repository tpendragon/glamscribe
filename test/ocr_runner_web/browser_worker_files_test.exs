defmodule OcrRunnerWeb.BrowserWorkerFilesTest do
  use ExUnit.Case, async: true

  @dir Path.expand("../../browser_worker", __DIR__)

  defp local_imports(file) do
    src = File.read!(Path.join(@dir, file))

    Regex.scan(~r/(?:from|import\()\s*"\.\/([\w.-]+\.js)"/, src, capture: :all_but_first)
    |> List.flatten()
  end

  test "every module the worker imports is served at /volunteer" do
    served = OcrRunnerWeb.Endpoint.browser_worker_files()
    imports = Enum.flat_map(served -- ["index.html"], &local_imports/1)

    assert "script.js" in imports
    for f <- imports, do: assert(f in served, "#{f} is imported but not served")
  end

  test "the worker waits out the coordinator's 429s (Retry-After) on every API call" do
    src = File.read!(Path.join(@dir, "worker.js"))
    assert src =~ ~S|res.headers.get("retry-after")|
    assert src =~ ~S|polite(() => fetch(coordinator + "/api/v1/demand"|
    assert src =~ ~S|polite(() => fetch(coordinator + path, { method: "POST"|
  end

  test "the served files are the top-level .js files the Dockerfile copies" do
    js = @dir |> Path.join("*.js") |> Path.wildcard() |> Enum.map(&Path.basename/1)
    served = OcrRunnerWeb.Endpoint.browser_worker_files()

    assert Enum.sort(js) == Enum.sort(served -- ["index.html"])
    assert File.regular?(Path.join(@dir, "index.html"))
  end
end
