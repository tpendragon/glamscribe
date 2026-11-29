# Score Nemotron Parse output (browser JSON from bench_ocr.mjs, or the JSON
# lines of nemotron_export.py) from its raw tagged text, with the same
# post-processing as PageProcessor.postprocess(:nemotron, _) and the eval metric.
#   mix run --no-start browser_worker/score_nemotron.exs browser_worker/results/<file> ...
Application.ensure_all_started(:jason)

# KEEP_PICTURE=1: what-if that keeps the text of <class_Picture> blocks
# (production drops them; a q4 read once put a whole poster's text in one).
keep_picture = System.get_env("KEEP_PICTURE") == "1"

post = fn t ->
  t
  |> String.split(~r/\n\s*\n/u)
  |> Enum.reject(&(not keep_picture and String.contains?(&1, "<class_Picture>")))
  |> Enum.map(&String.replace(&1, ~r/<(x|y)_[0-9.]+>|<class_[A-Za-z_-]+>/u, ""))
  |> Enum.join("\n\n")
  |> String.replace(~r/\\([*_#\[\]()`~>|-])/u, "\\1")
  |> OcrRunner.HtmlText.to_text()
end

for f <- System.argv() do
  body = File.read!(f)

  {meta, results} =
    if String.ends_with?(f, ".jsonl"),
      do: {%{}, body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)},
      else: (run = Jason.decode!(body); {run, run["results"] || []})

  IO.puts("\n## #{Path.basename(f)}  load_ms=#{round(meta["load_ms"] || 0)} peak_rss_mb=#{meta["peak_rss_mb"]}")

  {errs, chars} =
    Enum.reduce(results, {0.0, 0}, fn r, {e, n} ->
      ref = File.read!("evals/ground_truth/#{r["spec"]}.md")
      s = OcrRunner.Metrics.score(post.(r["raw"]), ref)
      len = String.length(ref)
      secs = (r["elapsed_ms"] && r["elapsed_ms"] / 1000) || (r["vision_s"] || 0) + (r["decode_s"] || 0)

      IO.puts(
        "#{r["spec"]}\tcer=#{Float.round(s.cer, 4)}\tref_chars=#{len}\t#{Float.round(secs * 1.0, 1)} s\t" <>
          "tok=#{r["new_tokens"] || r["tokens"]}\ttok/s=#{r["tok_per_s"] && Float.round(r["tok_per_s"] * 1.0, 1)}" <>
          "\tfirst=#{r["first_token_ms"] && round(r["first_token_ms"])}ms"
      )

      {e + s.cer * len, n + len}
    end)

  if chars > 0, do: IO.puts("char-weighted cer=#{Float.round(errs / chars, 4)} over #{length(results)} pages")
end
