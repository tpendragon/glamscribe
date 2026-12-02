# mix run browser_worker/bench/layout_elixir.exs -> browser_worker/results/layout_elixir.json
# Reference layout output (GlamScribe.LayoutModel via Ortex) for the eval images,
# compared against the browser port by bench_layout.mjs.
pages = Path.wildcard("evals/images/*.jpg") |> Enum.sort()

out =
  for path <- pages do
    {:ok, r} = GlamScribe.LayoutModel.detect(File.read!(path))
    IO.puts("#{Path.basename(path)} #{length(r.regions)} regions #{r.elapsed_ms} ms")
    Map.put(r, :page, Path.basename(path, ".jpg"))
  end

File.write!("browser_worker/results/layout_elixir.json", Jason.encode!(out, pretty: true))
