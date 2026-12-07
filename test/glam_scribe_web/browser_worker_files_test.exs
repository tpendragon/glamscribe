defmodule GlamScribeWeb.BrowserWorkerFilesTest do
  use ExUnit.Case, async: true

  @dir Path.expand("../../browser_worker", __DIR__)

  defp local_imports(file) do
    src = File.read!(Path.join(@dir, file))

    Regex.scan(~r/(?:from|import\()\s*"\.\/([\w.-]+\.js)"/, src, capture: :all_but_first)
    |> List.flatten()
  end

  test "every module the worker imports is served at /volunteer" do
    served = GlamScribeWeb.Endpoint.browser_worker_files()
    imports = Enum.flat_map(served -- ["index.html"], &local_imports/1)

    assert "script.js" in imports
    for f <- imports, do: assert(f in served, "#{f} is imported but not served")
  end

  test "kraken.js's Python files are served and copied into the image" do
    kraken = File.read!(Path.join(@dir, "kraken.js"))
    [list] = Regex.run(~r/const KOCR_FILES = \[(.*?)\];/, kraken, capture: :all_but_first)
    files = Regex.scan(~r/"([\w\/.]+\.py)"/, list, capture: :all_but_first) |> List.flatten()

    assert "pipeline.py" in files
    for f <- files, do: assert(File.regular?(Path.join([@dir, "kocr", f])), "kocr/#{f} missing")

    assert File.read!(Path.expand("../../Dockerfile", __DIR__)) =~
             "COPY browser_worker/kocr ./kocr"

    # and not dockerignored (the ignore file is an allowlist), or the build fails
    assert File.read!(Path.expand("../../.dockerignore", __DIR__)) =~ "\n!browser_worker/kocr/\n"

    # the worker loads it for the kraken runner and tells it the direction
    worker = File.read!(Path.join(@dir, "worker.js"))
    assert worker =~ ~S|runner === "kraken"|
    assert worker =~ ~S|rtl: ["hebrew", "arabic", "syriac"]|
  end

  test "the worker waits out the coordinator's 429s (Retry-After) on every API call" do
    src = File.read!(Path.join(@dir, "worker.js"))
    assert src =~ ~S|res.headers.get("retry-after")|
    assert src =~ ~S|polite(() => fetch(coordinator + "/api/v1/demand"|
    assert src =~ ~S|polite(() => fetch(coordinator + path, { method: "POST"|
  end

  test "the volunteer's institution preference reaches demand and leases" do
    worker = File.read!(Path.join(@dir, "worker.js"))
    assert worker =~ ~S|institutions = [] }|
    assert worker =~ ~S|"?institutions=" + encodeURIComponent(prefer.join(","))|
    assert worker =~ ~S|"/api/v1/demand" + demandQuery|
    assert worker =~ ~S|tasks: ["route", "ocr"], ...preferBody|

    # the contribute page's hook remembers it and hands it to the worker
    hook = File.read!(Path.expand("../../lib/glam_scribe_web/live/contribute_live.ex", __DIR__))
    assert hook =~ ~S|const INST = "ocr_volunteer_institutions"|
    assert hook =~ ~S|this.pushEvent("institutions_pref", { institutions: prefs })|
    assert hook =~ ~S|this.cfg = { coordinator: location.origin, token, models, institutions,|
  end

  test "a GPU failure restarts the worker with its lease, and both hosts honour it" do
    worker = File.read!(Path.join(@dir, "worker.js"))
    # first failure: a fresh worker retries the same lease (at the fallback size)
    assert worker =~ ~S|resume: { unit, hosting, attempt: attempt + 1 }|
    assert worker =~ ~S|read.max_pixels = fallback|
    # a resumed worker skips leasing (as does one holding the page it
    # leased during the last read)
    assert worker =~ ~S|let unit = resumed?.unit \|\| early?.unit;|
    assert worker =~ ~S|const early = !resumed && ahead ? await ahead : null;|

    # the volunteer page (ContributeLive's hook) and the dev page both respawn
    hook = File.read!(Path.expand("../../lib/glam_scribe_web/live/contribute_live.ex", __DIR__))
    assert hook =~ ~S|if (data.type === "restart") {|
    assert hook =~ ~S|this.spawn(data.cfg)|
    assert File.read!(Path.join(@dir, "index.html")) =~ ~S|spawn(data.cfg)|

    # Chandra falls back to the size its eval run measured
    assert File.read!(Path.join(@dir, "ocr.js")) =~ "fallbackPixels: 1_200_000"
  end

  test "each transformers.js model is pinned to a Hub commit (cached old files aren't reused)" do
    ocr = File.read!(Path.join(@dir, "ocr.js"))

    for model <- ~w(LightOnOCR-3-1B-ONNX LightOnOCR-3-4B-ONNX chandra-ocr-2-ONNX) do
      [entry] = Regex.run(~r/"tpendragon\/#{model}": \{.*?\n  \},/s, ocr)
      assert entry =~ ~r/revision: "[0-9a-f]{40}"/, "#{model} has no pinned revision"
    end

    # and loadOcr passes it to both from_pretrained calls
    assert ocr =~ ~S|AutoProcessor.from_pretrained(model, revision ? { revision } : {})|
    assert ocr =~ ~S|...(revision ? { revision } : {}),|
  end

  test "browsers fetch the page models from the Hub commit the manifest pins" do
    worker = File.read!(Path.join(@dir, "worker.js"))
    rev = GlamScribe.Weights.entry("pp_doclayout_v3_fp16.onnx")["revision"]

    assert worker =~
             ~s|"https://huggingface.co/tpendragon/ocr-runner-page-models/resolve/#{rev}/"|

    assert worker =~ ~S|router.loadRouter("wasm", PAGE_MODELS)|
    assert worker =~ ~S|script.loadScript("wasm", PAGE_MODELS)|
    assert worker =~ ~S|const url = PAGE_MODELS + "pp_doclayout_v3_fp16.onnx";|
    assert worker =~ ~S|await client.load(url);|
    refute worker =~ "/models/"
  end

  test "the served files are the top-level .js files the Dockerfile copies, and the terminal volunteer" do
    js = @dir |> Path.join("*.js") |> Path.wildcard() |> Enum.map(&Path.basename/1)
    served = GlamScribeWeb.Endpoint.browser_worker_files()

    assert Enum.sort(js) == Enum.sort(served -- ["index.html", "cli.mjs", "cli.sh"])
    assert "cli.mjs" in served and "cli.sh" in served
    assert File.regular?(Path.join(@dir, "index.html"))
  end

  # behaviour: browser_worker/test/cli_volunteer.test.mjs
  test "the command-line browser volunteer offers the models /contribute does" do
    root = Path.expand("../..", __DIR__)
    hook = File.read!(Path.join(root, "lib/glam_scribe_web/live/contribute_live.ex"))
    cli = File.read!(Path.join(root, "browser_worker/cli.mjs"))
    [models] = Regex.run(~r/@models \[(.*?)\n  \]/s, hook, capture: :all_but_first)

    ids = fn src ->
      ~r/"(tpendragon\/[^"]+-ONNX)"/ |> Regex.scan(src) |> Enum.map(&List.last/1) |> Enum.sort()
    end

    [cli_models] = Regex.run(~r/export const MODELS = \{(.*?)\};/s, cli, capture: :all_but_first)

    assert ids.(models) != []
    assert ids.(cli_models) == ids.(models)

    # and /contribute's terminal command names them as the CLI does
    pairs =
      ~r/"?([\w-]+)"?: "(tpendragon\/[^"]+)"/
      |> Regex.scan(cli_models)
      |> Map.new(fn [_, name, id] -> {id, name} end)

    assert GlamScribeWeb.VolunteerCommand.names() == pairs
    # it runs the site's own worker, as the tab does
    assert cli =~ ~s|new Worker("/volunteer/worker.js", { type: "module" })|
  end
end
