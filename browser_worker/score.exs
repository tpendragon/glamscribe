# Score browser OCR output with the same metric as evals/ (OcrRunner.Metrics).
#   mix run --no-start browser_worker/score.exs browser_worker/results/ocr_*.json
Application.ensure_all_started(:jason)

for f <- System.argv() do
  run = f |> File.read!() |> Jason.decode!()
  IO.puts("\n## #{Path.basename(f)}  load_ms=#{round(run["load_ms"] || 0)} peak_rss_mb=#{run["peak_rss_mb"]}")

  rows =
    for r <- run["results"] || [] do
      [page | _] = String.split(r["spec"], "@")
      ref = File.read!("evals/ground_truth/#{page}.md")
      s = OcrRunner.Metrics.score(r["text"], ref)

      IO.puts(
        "#{r["spec"]}\tcer=#{Float.round(s.cer, 4)}\twer=#{Float.round(s.wer, 4)}\t" <>
          "#{round(r["elapsed_ms"])}ms\tfirst=#{round(r["first_token_ms"])}ms\t" <>
          "tok=#{r["new_tokens"]}\ttok/s=#{r["tok_per_s"] && Float.round(r["tok_per_s"] * 1.0, 1)}\timg=#{inspect(r["image_size"])}"
      )

      s.cer
    end

  if rows != [], do: IO.puts("mean cer=#{Float.round(Enum.sum(rows) / length(rows), 4)}")

  # Crops ("page@x,y,w,h"): join each page's crop texts in order and score the page.
  for {page, rs} <- Enum.group_by(run["results"] || [], &hd(String.split(&1["spec"], "@"))),
      Enum.any?(rs, &String.contains?(&1["spec"], "@")) do
    text = Enum.map_join(rs, "\n\n", & &1["text"])
    s = OcrRunner.Metrics.score(text, File.read!("evals/ground_truth/#{page}.md"))
    ms = rs |> Enum.map(& &1["elapsed_ms"]) |> Enum.sum() |> round()
    IO.puts("#{page} (#{length(rs)} crops joined)\tcer=#{Float.round(s.cer, 4)}\t#{ms}ms total")
  end
end
