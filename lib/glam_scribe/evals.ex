defmodule GlamScribe.Evals do
  @moduledoc """
  Runs a pipeline over the hand-transcribed eval set in `evals/` and records
  results in the database (for the dashboard) and as JSON in `evals/runs/`
  (durable, diffable history).
  """

  import Ecto.Query
  require Logger
  alias GlamScribe.{Metrics, PageProcessor, Repo}
  alias GlamScribe.Evals.{Result, Run}

  def eval_dir, do: Application.get_env(:glam_scribe, :eval_dir, GlamScribe.Paths.path("evals"))

  def pages do
    Path.wildcard(Path.join(eval_dir(), "pages*.json"))
    |> Enum.flat_map(&(&1 |> File.read!() |> Jason.decode!(keys: :atoms)))
    |> Enum.map(fn p ->
      gt = Path.join([eval_dir(), "ground_truth", p.id <> ".md"])
      tbl = Path.join([eval_dir(), "ground_truth", p.id <> ".table.json"])
      dip = Path.join([eval_dir(), "ground_truth", p.id <> ".diplomatic.md"])

      p
      |> Map.put(:ground_truth, if(File.exists?(gt), do: File.read!(gt)))
      |> Map.put(:diplomatic_truth, if(File.exists?(dip), do: File.read!(dip)))
      |> Map.put(:table_truth, if(File.exists?(tbl), do: tbl |> File.read!() |> Jason.decode!()))
    end)
  end

  @doc """
  Whether an eval page serves as a hidden gold page for volunteers
  (`"gold": true` in its `evals/pages*.json` entry; see
  `GlamScribe.Volunteer.import_gold/1`). Its transcription and every model's
  output on it are admin-only; only aggregate scores are public.
  """
  def gold?(page), do: Map.get(page, :gold) == true

  @doc "The eval pages designated as volunteer gold (`gold?/1`)."
  def gold_pages, do: Enum.filter(pages(), &gold?/1)

  @doc "Ids of the gold eval pages."
  def gold_ids, do: MapSet.new(gold_pages(), & &1.id)

  @doc """
  Download the eval page images the browser benches read
  (`evals/images/ID.jpg`, longest side 2000 px) from each page's IIIF image
  service, skipping ones already on disk (`force: true` re-downloads). They
  aren't kept in git: native evals fetch from IIIF themselves, and anyone can
  rebuild the folder with `mix ocr.evals.fetch_images`. Options: `:only`
  (category prefixes), `:ids` (page ids), `:force`, `:req_options`. Returns
  `%{fetched: n, present: n, failed: [{id, reason}]}`.
  """
  def fetch_images(opts \\ []) do
    only = Keyword.get(opts, :only, [])
    ids = Keyword.get(opts, :ids, [])
    dir = Path.join(eval_dir(), "images")
    File.mkdir_p!(dir)

    pages()
    |> Enum.filter(
      &(&1.image_service &&
          (only == [] or Enum.any?(only, fn c -> String.starts_with?(&1.category, c) end)) &&
          (ids == [] or &1.id in ids))
    )
    |> Enum.reduce(%{fetched: 0, present: 0, failed: []}, fn p, acc ->
      path = Path.join(dir, p.id <> ".jpg")

      if File.exists?(path) and not Keyword.get(opts, :force, false) do
        %{acc | present: acc.present + 1}
      else
        case download_image(p.image_service, path, opts) do
          :ok -> %{acc | fetched: acc.fetched + 1}
          {:error, r} -> %{acc | failed: acc.failed ++ [{p.id, r}]}
        end
      end
    end)
  end

  defp download_image(service, path, opts) do
    part = path <> ".part"

    result =
      [
        url: GlamScribe.IIIF.image_url(service, 2000),
        into: File.stream!(part),
        receive_timeout: 120_000,
        retry: :transient
      ]
      |> GlamScribe.HTTP.new(Keyword.get(opts, :req_options, []))
      |> Req.get()

    case result do
      {:ok, %{status: 200}} ->
        File.rename!(part, path)
        :ok

      {:ok, %{status: s}} ->
        File.rm(part)
        {:error, {:http, s}}

      {:error, e} ->
        File.rm(part)
        {:error, e}
    end
  end

  @doc "Language hints derived from the eval category prefix."
  def hints("med_" <> lang), do: hints(med_lang(lang))
  # table pages: the language after the prefix, as a real page's catalog
  # language would give (without it a Chinese table was routed as Arabic)
  def hints("table_" <> lang), do: hints(lang)

  def hints(category) do
    case String.split(category, "_") |> hd() do
      "el" -> %{expected_scripts: [:greek], direction: "ltr"}
      "greek" -> %{expected_scripts: [:greek], direction: "ltr"}
      "he" -> %{expected_scripts: [:hebrew], direction: "rtl"}
      "yi" -> %{expected_scripts: [:hebrew], direction: "rtl"}
      "hebrew" -> %{expected_scripts: [:hebrew], direction: "rtl"}
      "geniza" -> %{expected_scripts: [:hebrew], direction: "rtl"}
      "latin" -> %{expected_scripts: [:latin], direction: "ltr"}
      "zh" -> %{expected_scripts: [:han], direction: "ltr"}
      "en" -> %{expected_scripts: [:latin], direction: "ltr"}
      "ru" -> %{expected_scripts: [:cyrillic], direction: "ltr"}
      "ja" -> %{expected_scripts: [:han, :kana], direction: "vertical_rtl"}
      "ar" -> %{expected_scripts: [:arabic], direction: "rtl"}
      "ur" -> %{expected_scripts: [:arabic], direction: "rtl"}
      "es" -> %{expected_scripts: [:latin], direction: "ltr"}
      # other Latin-script European print (each page's catalog says which)
      "eu" -> %{expected_scripts: [:latin], direction: "ltr"}
      "fa" -> %{expected_scripts: [:arabic], direction: "rtl"}
      "ko" -> %{expected_scripts: [:hangul, :han], direction: "ltr"}
      _ -> %{}
    end
  end

  @doc """
  Import a browser benchmark (`browser_worker/bench/bench_ocr.mjs` results, one or
  more files for the same model and read settings; later files win per page)
  as a finished eval run, so browser models sit in the matrix and serve as
  routing evidence (`GlamScribe.RoutingPolicy`) like any other pipeline.

  `pipeline` is the browser pipeline (e.g. "browser-lighton3-1b"); `read` the
  read options the bench used (`%{"mode" => "page", "max_side" => 1540}`).
  Text gets the cleanup the coordinator applies to that pipeline's
  submissions (`Volunteer.clean/1`) before scoring.
  """
  def import_browser(files, pipeline, read, opts \\ []) do
    by_page =
      for f <- List.wrap(files),
          r <- (f |> File.read!() |> Jason.decode!())["results"] || [],
          is_binary(r["text"]),
          reduce: %{} do
        # the model's raw output where the bench saved it (Nemotron), so the
        # coordinator's cleanup is the one that's scored
        acc ->
          Map.put(acc, r["spec"] |> String.split("@") |> hd(), %{
            r
            | "text" => r["raw"] || r["text"]
          })
      end

    gt = pages() |> Enum.filter(& &1.ground_truth) |> Map.new(&{&1.id, &1})

    run =
      Repo.insert!(%Run{
        pipeline: pipeline,
        notes:
          Keyword.get(
            opts,
            :notes,
            "browser bench: " <> Enum.map_join(List.wrap(files), ", ", &Path.basename/1)
          ),
        config: %{
          "layout" => true,
          "browser" => true,
          "read" => read,
          "sources" => Enum.map(List.wrap(files), &Path.basename/1)
        }
      })

    results =
      for {id, r} <- Enum.sort(by_page), p = gt[id] do
        text = GlamScribe.Volunteer.clean(%{"pipeline" => pipeline, "text" => r["text"]})["text"]
        m = Metrics.score(text, p.ground_truth)

        stats =
          Map.merge(
            Metrics.score_reordered(text, p.ground_truth),
            Map.take(m, [:ref_chars, :hyp_chars])
          )

        stats =
          if p[:table_truth],
            do: Map.put(stats, :table, GlamScribe.Tables.score(text, p.table_truth)),
            else: stats

        {m, stats} = order_free(m, stats, p.category)

        Repo.insert!(%Result{
          eval_run_id: run.id,
          page_key: id,
          category: p.category,
          cer: m.cer,
          wer: m.wer,
          bow_f1: m.bow_f1,
          elapsed_ms: round(r["elapsed_ms"] || 0),
          output: text,
          regions: browser_regions(pipeline, r["text"], p),
          stats: stats
        })
      end

    run =
      run |> Ecto.Changeset.change(summary: summarize(results), status: "done") |> Repo.update!()

    write_json(run, results)
    {:ok, run, results}
  end

  @doc """
  Regions for an imported browser result, for the eval page viewer. The
  benches don't run the layout model, so only a model that reports its own
  blocks has any: Nemotron Parse (boxes from its raw output).
  """
  def browser_regions("browser-nemotron", raw, page),
    do: PageProcessor.nemotron_regions(raw, page.width, page.height)

  def browser_regions(_pipeline, _raw, _page), do: []

  @doc """
  Where the router sends each eval category's pages today: for every page,
  `PageRouter.decide/4` on the page's known attributes (scripts, material and
  layout from `router/data/eval_key.json`, else from the category; table vs
  TOC from the category; the catalogue language a real item would carry), for
  volunteers and for the accurate profile. Returns
  `%{category => %{volunteer: [{pipeline, pages}], accurate: [{pipeline, pages}]}}`.
  It reruns the live routing table, so it never drifts from it.
  """
  def routes do
    key = eval_key()

    pages()
    |> Enum.group_by(& &1.category)
    |> Map.new(fn {cat, ps} ->
      decide = fn profile ->
        ps
        |> Enum.map(fn p ->
          c = route_attrs(cat, Map.get(key, p.id))

          GlamScribe.PageRouter.decide(c, hints(cat)[:expected_scripts], profile, catalog(p, cat)).pipeline
        end)
        |> Enum.frequencies()
        |> Enum.sort_by(fn {pl, n} -> {-n, pl} end)
      end

      {cat, %{volunteer: decide.(:volunteer), accurate: decide.(:accurate)}}
    end)
  end

  @doc """
  The catalog record a real item would carry for an eval page: the
  category's language, and the page's `catalog` metadata (title, date) where
  the pages file has it, keyed as `GlamScribe.IIIF` stores it.
  """
  def catalog(page, cat \\ nil) do
    md = for {k, v} <- page[:catalog] || %{}, into: %{}, do: {to_string(k), v}
    %{language: md["Language"] || language(cat || page.category), metadata: md}
  end

  defp eval_key do
    path = GlamScribe.Paths.path("router/data/eval_key.json")
    if File.exists?(path), do: path |> File.read!() |> Jason.decode!(), else: %{}
  end

  defp route_attrs(cat, k) do
    k = k || %{}
    first = fn field, default -> List.first(k[field] || []) || default end
    visual? = String.starts_with?(cat, "visual")

    material =
      cond do
        visual? -> "none"
        cat =~ "handwriting" -> "handwritten_modern"
        cat =~ "typescript" -> "typewritten"
        cat =~ ~r/manuscript|^med_|^geniza/ -> "manuscript_premodern"
        cat =~ "woodblock" -> "woodblock"
        true -> "printed"
      end

    table_kind =
      cond do
        String.starts_with?(cat, "table_") -> "table"
        String.ends_with?(cat, "_toc") -> "toc"
        true -> nil
      end

    %{
      "scripts" => k["scripts"] || [],
      "material" => first.("material", material),
      "layout" => first.("layout", if(visual?, do: "image_only", else: "simple")),
      "has_text" => if(is_boolean(k["has_text"]), do: k["has_text"], else: not visual?),
      "rotate" => 0,
      "table_kind" => table_kind
    }
  end

  # the catalogue language a real item in the category would carry
  @doc false
  def language(cat) do
    case cat |> String.replace_prefix("table_", "") |> String.replace_prefix("med_", "") do
      "en" <> _ -> "English"
      "es" <> _ -> "Spanish"
      "ru" <> _ -> "Russian"
      "el" <> _ -> "Greek, Modern (1453-)"
      "greek" <> _ -> "Greek, Ancient (to 1453)"
      "he" <> _ -> "Hebrew"
      "geniza" <> _ -> "Hebrew"
      "zh" <> _ -> "Chinese"
      "ja" <> _ -> "Japanese"
      "ar" <> _ -> "Arabic"
      "ur" <> _ -> "Urdu"
      "fa" <> _ -> "Persian"
      "ko" <> _ -> "Korean"
      "latin" <> _ -> "Latin"
      _ -> nil
    end
  end

  defp med_lang(lang) do
    cond do
      String.starts_with?(lang, "greek") -> "greek"
      String.starts_with?(lang, "hebrew") -> "hebrew"
      String.starts_with?(lang, "arabic") -> "ar"
      true -> "latin"
    end
  end

  @doc """
  Options: `:categories` (list of prefixes/categories to include),
  `:notes`, `:layout` (false = whole-page recognition), `:concurrency`.
  """
  def run(pipeline, opts \\ []) do
    cats = Keyword.get(opts, :categories)

    pages =
      pages()
      |> Enum.filter(& &1.ground_truth)
      |> Enum.filter(fn p ->
        cats == nil or Enum.any?(cats, &String.starts_with?(p.category, &1))
      end)

    config = %{
      layout: Keyword.get(opts, :layout, true),
      categories: cats,
      tiers:
        GlamScribe.Models.pipeline(pipeline) |> Enum.map(&Map.take(&1, [:name, :model, :backend]))
    }

    run =
      Repo.insert!(%Run{pipeline: pipeline, notes: Keyword.get(opts, :notes), config: config})

    results =
      for p <- pages do
        Logger.info("eval #{pipeline}: #{p.id}")

        page =
          Map.merge(
            %{image_service: p.image_service, width: p.width, height: p.height},
            hints(p.category)
          )

        {output, regions, stats, ms} =
          case PageProcessor.process(page, pipeline, Keyword.take(opts, [:layout, :concurrency])) do
            {:ok, r} ->
              {r.text, json_safe(r.regions),
               %{
                 tiers_used: r.tiers_used,
                 flagged: r.flagged,
                 layout_ms: r.layout_ms,
                 confidence: r.confidence
               }, r.elapsed_ms}

            {:error, e} ->
              {"", [], %{error: inspect(e)}, 0}
          end

        m = Metrics.score(output, p.ground_truth)
        stats = Map.merge(stats, Metrics.score_reordered(output, p.ground_truth))

        # medieval pages: also score against the unexpanded (graphemic)
        # transcription; HTR models trained on CATMuS emit abbreviations as-is
        stats =
          if p[:diplomatic_truth],
            do: Map.put(stats, :cer_diplomatic, Metrics.score(output, p.diplomatic_truth).cer),
            else: stats

        stats =
          if p[:table_truth],
            do: Map.put(stats, :table, GlamScribe.Tables.score(output, p.table_truth)),
            else: stats

        {m, stats} = order_free(m, stats, p.category)

        res =
          Repo.insert!(%Result{
            eval_run_id: run.id,
            page_key: p.id,
            category: p.category,
            cer: m.cer,
            wer: m.wer,
            bow_f1: m.bow_f1,
            elapsed_ms: ms,
            output: output,
            regions: regions,
            stats: Map.merge(stats, Map.take(m, [:ref_chars, :hyp_chars]))
          })

        Logger.info("  cer=#{m.cer} wer=#{m.wer} bow_f1=#{m.bow_f1} #{ms}ms")
        res
      end

    summary = summarize(results)

    run =
      run
      |> Ecto.Changeset.change(summary: summary, status: "done")
      |> Repo.update!()

    write_json(run, results)
    {:ok, run, results}
  end

  @doc """
  Recompute metrics for every stored result from its saved output against
  the *current* ground truth and metric code, then re-summarize each run.
  Use after fixing ground truth or changing normalization.
  """
  def rescore_all do
    by_key = pages() |> Map.new(&{&1.id, &1})

    for run <- Repo.all(from r in Run, where: r.status == "done", preload: :results) do
      results =
        for res <- run.results do
          case by_key[res.page_key] do
            %{ground_truth: gt} = p when is_binary(gt) ->
              m = Metrics.score(res.output, gt)

              stats =
                (res.stats || %{})
                |> Map.merge(%{"ref_chars" => m.ref_chars, "hyp_chars" => m.hyp_chars})
                |> Map.merge(json_safe(Metrics.score_reordered(res.output, gt)))
                |> then(fn st ->
                  if p[:diplomatic_truth],
                    do:
                      Map.put(
                        st,
                        "cer_diplomatic",
                        Metrics.score(res.output, p.diplomatic_truth).cer
                      ),
                    else: st
                end)
                |> then(fn st ->
                  if p[:table_truth],
                    do:
                      Map.put(
                        st,
                        "table",
                        json_safe(GlamScribe.Tables.score(res.output, p.table_truth))
                      ),
                    else: st
                end)

              {m, stats} = order_free(m, stats, p.category)

              res
              |> Ecto.Changeset.change(cer: m.cer, wer: m.wer, bow_f1: m.bow_f1, stats: stats)
              |> Repo.update!()

            _ ->
              res
          end
        end

      run |> Ecto.Changeset.change(summary: summarize(results)) |> Repo.update!()
    end
    |> length()
  end

  # eval categories with no one reading order (a poster's blocks): a page's
  # CER there is the order-free one (`Metrics.score_reordered/2`'s cer_ro),
  # and the order-sensitive one is kept in its stats as cer_ordered
  @order_free ~w(es_poster)

  @doc """
  Whether an eval category is scored without regard to reading order.

      iex> GlamScribe.Evals.order_free?("es_poster")
      true
      iex> GlamScribe.Evals.order_free?("es_print")
      false
  """
  def order_free?(category), do: category in @order_free

  @doc false
  def order_free(m, stats, category) do
    {key, ordered} =
      if Map.has_key?(stats, "cer_ro"),
        do: {"cer_ro", "cer_ordered"},
        else: {:cer_ro, :cer_ordered}

    case stats[key] do
      ro when is_number(ro) ->
        if order_free?(category),
          do: {%{m | cer: ro}, Map.put(stats, ordered, m.cer)},
          else: {m, stats}

      _ ->
        {m, stats}
    end
  end

  def summarize(results) do
    by_cat =
      results
      |> Enum.group_by(& &1.category)
      |> Map.new(fn {c, rs} -> {c, agg(rs)} end)

    %{"overall" => agg(results), "by_category" => by_cat}
  end

  defp agg([]), do: %{}

  defp agg(rs) do
    n = length(rs)
    mean = fn f -> Float.round(Enum.sum(Enum.map(rs, f)) / n, 4) end

    %{
      "pages" => n,
      "cer" => mean.(& &1.cer),
      "wer" => mean.(& &1.wer),
      "bow_f1" => mean.(& &1.bow_f1),
      # character-weighted CER: total edits / total reference chars, so tiny
      # pages (a two-word note) don't dominate the average
      "cer_w" => weighted_cer(rs),
      "table_row_f1" => table_mean(rs, :row_f1),
      "toc_page_acc" => table_mean(rs, :page_acc),
      "cer_dipl" => stat_mean(rs, :cer_diplomatic),
      "cer_ro" => stat_mean(rs, :cer_ro),
      "order_tau" => stat_mean(rs, :order_tau),
      "sec_per_page" => Float.round(Enum.sum(Enum.map(rs, & &1.elapsed_ms)) / n / 1000, 1)
    }
  end

  defp stat_mean(rs, key) do
    vals = for r <- rs, v = r.stats[key] || r.stats[to_string(key)], is_number(v), do: v
    if vals == [], do: nil, else: Float.round(Enum.sum(vals) / length(vals), 4)
  end

  defp table_mean(rs, key) do
    vals =
      for r <- rs,
          t = r.stats[:table] || r.stats["table"],
          t != nil,
          v = t[key] || t[to_string(key)],
          is_number(v),
          do: v

    if vals == [], do: nil, else: Float.round(Enum.sum(vals) / length(vals), 4)
  end

  defp weighted_cer(rs) do
    {edits, chars} =
      Enum.reduce(rs, {0, 0}, fn r, {e, c} ->
        n = r.stats[:ref_chars] || r.stats["ref_chars"] || 0
        {e + r.cer * n, c + n}
      end)

    if chars == 0, do: 0.0, else: Float.round(edits / chars, 4)
  end

  defp write_json(run, results) do
    dir = Application.get_env(:glam_scribe, :eval_runs_dir, Path.join(eval_dir(), "runs"))
    File.mkdir_p!(dir)
    ts = Calendar.strftime(run.inserted_at, "%Y%m%dT%H%M%S")
    gold = gold_ids()

    data = %{
      id: run.id,
      pipeline: run.pipeline,
      notes: run.notes,
      config: run.config,
      summary: run.summary,
      at: run.inserted_at,
      pages:
        Enum.map(results, fn r ->
          %{
            page: r.page_key,
            category: r.category,
            cer: r.cer,
            wer: r.wer,
            bow_f1: r.bow_f1,
            elapsed_ms: r.elapsed_ms,
            stats: r.stats
          }
          |> Map.merge(public_output(r.page_key, r.output, gold))
        end)
    }

    File.write!(
      Path.join(dir, "#{ts}_#{run.id}_#{run.pipeline}.json"),
      Jason.encode!(data, pretty: true)
    )
  end

  @doc """
  A page's output as a run record keeps it (`%{output: text}`), or `%{}` for
  a gold page (`gold?/1`): its outputs are admin-only, and the records are
  public.
  """
  def public_output(page_key, output, gold_ids \\ gold_ids()) do
    if is_binary(output) and not MapSet.member?(gold_ids, page_key),
      do: %{output: output},
      else: %{}
  end

  def json_safe(term), do: term |> Jason.encode!() |> Jason.decode!()

  @doc "Queue an eval run on Oban (:evals queue, one at a time)."
  def enqueue(pipeline, opts \\ []) do
    _ = GlamScribe.Models.pipeline(pipeline)

    %{
      pipeline: pipeline,
      notes: Keyword.get(opts, :notes),
      layout: Keyword.get(opts, :layout, true),
      categories: Keyword.get(opts, :categories)
    }
    |> GlamScribe.Workers.RunEval.new(priority: Keyword.get(opts, :priority, 0))
    |> Oban.insert()
  end

  @doc "Eval jobs that are waiting or executing, oldest first."
  def queued_jobs do
    Repo.all(
      from j in Oban.Job,
        where:
          j.queue == "evals" and j.state in ["available", "scheduled", "executing", "retryable"],
        order_by: [asc: j.id]
    )
  end

  @doc "Runs still in progress, with how many pages they've scored."
  def running_runs do
    Repo.all(
      from r in Run,
        left_join: e in assoc(r, :results),
        where: r.status == "running",
        group_by: r.id,
        order_by: [desc: r.id],
        select: {r, count(e.id)}
    )
  end

  def total_pages, do: pages() |> Enum.count(& &1.ground_truth)

  # ---- queries for the UI ----------------------------------------------------

  def list_runs do
    Repo.all(from r in Run, order_by: [desc: r.id])
  end

  def get_run!(id),
    do: Repo.get!(Run, id) |> Repo.preload(results: from(r in Result, order_by: r.page_key))

  @doc """
  For a category: its eval pages, and the latest finished result per
  {pipeline, layout?} for each page.
  Returns `{pages, rows}` where rows are
  `%{label, run_id, cer_w_by_page: %{page_key => {cer, result_id}}, mean}`.
  """
  def category_matrix(category) do
    pages = pages() |> Enum.filter(&(&1.category == category))

    results =
      Repo.all(
        from r in Result,
          join: run in assoc(r, :eval_run),
          where: r.category == ^category and run.status == "done",
          order_by: [asc: run.id],
          preload: [eval_run: run]
      )

    rows =
      results
      |> Enum.group_by(fn r ->
        {r.eval_run.pipeline, Map.get(r.eval_run.config, "layout", true) != false}
      end)
      |> Enum.map(fn {{pipeline, layout}, rs} ->
        latest_run = rs |> Enum.map(& &1.eval_run_id) |> Enum.max()
        rs = Enum.filter(rs, &(&1.eval_run_id == latest_run))
        by_page = Map.new(rs, &{&1.page_key, {&1.cer, &1.eval_run_id}})
        cers = Enum.map(rs, & &1.cer)

        %{
          label: "#{pipeline}#{if layout, do: "", else: " (whole page)"}",
          run_id: latest_run,
          by_page: by_page,
          mean: if(cers == [], do: nil, else: Float.round(Enum.sum(cers) / length(cers), 3))
        }
      end)
      |> Enum.sort_by(&(&1.mean || 99))

    {pages, rows}
  end

  def categories do
    pages() |> Enum.map(& &1.category) |> Enum.frequencies() |> Enum.sort()
  end

  def results_for_page(key) do
    Repo.all(
      from r in Result,
        join: run in assoc(r, :eval_run),
        where: r.page_key == ^key,
        order_by: [desc: r.id],
        preload: [eval_run: run]
    )
  end
end
