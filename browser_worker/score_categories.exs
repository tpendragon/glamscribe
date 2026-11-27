# Per-category cer_w for browser OCR runs, comparable with eval runs.
#   mix run --no-start browser_worker/score_categories.exs PIPELINE results/ocr_a.json [results/ocr_b.json ...]
#
# Each page's text first gets the cleanup the coordinator applies to that
# pipeline's submissions (OcrRunner.Volunteer.clean/1, e.g. LightOn's
# invented figure descriptions). cer_w weights each page's CER by its
# reference length, as OcrRunner.Evals does.
Application.ensure_all_started(:jason)
[pipeline | files] = System.argv()

for f <- files do
  run = f |> File.read!() |> Jason.decode!()

  scored =
    for r <- run["results"] || [], r["text"] do
      [page | _] = String.split(r["spec"], "@")
      text = OcrRunner.Volunteer.clean(%{"pipeline" => pipeline, "text" => r["text"]})["text"]
      m = OcrRunner.Metrics.score(text, File.read!("evals/ground_truth/#{page}.md"))
      %{cat: page |> String.split("__") |> hd(), cer: m.cer, n: m.ref_chars, ms: r["elapsed_ms"]}
    end

  w = fn rs ->
    {e, c} = Enum.reduce(rs, {0, 0}, fn r, {e, c} -> {e + r.cer * r.n, c + r.n} end)
    if c == 0, do: 0.0, else: e / c
  end

  IO.puts("\n## #{Path.basename(f)} (#{length(scored)} pages)  overall cer_w=#{Float.round(w.(scored), 4)}")

  for {cat, rs} <- Enum.group_by(scored, & &1.cat) |> Enum.sort() do
    s = rs |> Enum.map(& &1.ms) |> Enum.sum() |> Kernel./(length(rs) * 1000)
    IO.puts("#{String.pad_trailing(cat, 18)} cer_w=#{:erlang.float_to_binary(w.(rs), decimals: 3)}  #{Float.round(s, 1)} s/page")
  end
end
