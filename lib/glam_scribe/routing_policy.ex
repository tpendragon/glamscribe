defmodule GlamScribe.RoutingPolicy do
  @moduledoc """
  The routing table for the `:accurate` and `:volunteer` profiles, driven by
  the evals with a human review step.

  - **Cells** (`cells/0`, in code): the kinds of page the router tells apart
    ("Chinese table", "English print", …), each with a predicate over the
    page's attributes, the eval categories that are evidence for it, and a
    default choice (the hand-made table this replaced).
  - **Evidence** (`evidence/0`): per-page eval results for every routable
    pipeline: native runs (all the eval pipelines that measure it, e.g.
    `chandra-page-gguf-q8` for `chandra-page`; latest result per page) and
    browser benches imported with `mix ocr.evals.import_browser`, per read
    setting.
  - **Proposal** (`propose/0`): per cell, from the candidates measured on
    every one of the cell's eval pages, ranked by character-weighted CER.
    Browser reads are preferred wherever they're close, since a native run
    needs a volunteer with the model installed and a capable machine:
    - *accurate*: the most accurate candidate, unless a browser read is
      within #{0.005} of it (within the cell's bar, 0.01 by default, for the
      browser copy of the best native model, e.g. Chandra 2 in a browser for
      `chandra-page`: the gap there is mostly quantization);
    - *volunteers*: the browser reads within the bar of the most accurate
      (twice the bar for that browser copy); of those within #{0.005} of the
      best of them, the one most volunteers can run (`browser_cost/1`:
      download and memory), and of those a read that boxes its blocks
      (LightOnOCR-3's grounding prompt). Native only when no browser read
      comes close.
    Cells with fewer than #{3} pages, a margin under 0.01 or a call near
    the bar are flagged.
  - **Approved table** (`approved/0`): what the router actually uses. The
    checked-in `priv/routing/approved.json` is the baseline (read-only, so it
    works in a release or container); approvals are rows in the
    `routing_approvals` table, the latest per cell in force, with who
    approved it, when and on what evidence. Proposals change nothing until
    approved on `/evals/routing` or with `mix ocr.routing approve`;
    `mix ocr.routing export` folds approvals back into the baseline file.

  No-text pages stay hand-written in `PageRouter`.
  """

  import Ecto.Query
  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Repo

  @bar 0.01
  # what a choice is: the accurate pick and how a browser reads it, the
  # volunteer pick and how a browser reads it
  @choice_keys ~w(accurate accurate_read volunteer read)
  @min_pages 3
  # browser variants this close to the best browser read count as as good
  @near 0.005

  # how few volunteers can run a browser model, lowest first: download and
  # peak memory (Kraken PP-OCRv6 ~0.1 GB with Pyodide / under 1 GB, no GPU
  # needed; Nemotron Parse 0.5 GB / ~3 GB; LightOn 3 1B 0.7 GB / ~4 GB;
  # LightOn 3 4B 3.3 GB / ~12 GB, opt-in; Chandra 2 3.3 GB / ~12 GB at
  # 2.6 MP, opt-in)
  @browser_cost %{
    "browser-kraken-ppocr" => 0,
    "browser-nemotron" => 1,
    "browser-lighton3-1b" => 2,
    "browser-lighton3-4b" => 3,
    "browser-chandra2" => 4
  }

  # a native pipeline -> the same model, quantized for the browser
  @same_model %{
    "chandra-page" => "browser-chandra2",
    "lighton4b" => "browser-lighton3-4b",
    "nemotron-page" => "browser-nemotron"
  }

  @doc "The browser copy of a native pipeline's model, if there is one."
  def same_model(pipeline), do: @same_model[pipeline]

  @doc "How few volunteers can run a browser pipeline (lower: more can); unknown ones last."
  def browser_cost(pipeline), do: Map.get(@browser_cost, pipeline, 99)

  # routable pipeline -> the eval pipelines that measure it ({name, layout?}).
  # Only runs with layout count: production always runs the layout model
  # (page-mode pipelines keep its regions), so a run with layout switched off
  # isn't what volunteers would produce.
  @measured_by %{
    "chandra-page" => [{"chandra-page-gguf-q8", true}, {"chandra-page", true}],
    "lighton4b" => [{"lighton4b-gguf-q8", true}, {"lighton4b", true}],
    "ovis" => [{"ovis", true}, {"ovis-gguf", true}],
    "genizah-v21b" => [{"genizah-v21b", true}],
    "tesseract" => [{"tesseract", true}],
    "nemotron-page" => [{"nemotron-page", true}],
    "qwen35-4b>chandra" => [{"qwen35-4b-gguf>chandra-gguf", true}, {"qwen35-4b>chandra", true}]
  }

  @doc "Routable non-browser pipelines with eval evidence, and their eval aliases."
  def measured_by, do: @measured_by

  @browser_results "browser_worker/results"

  @doc """
  The browser benches behind the browser routes (`mix ocr.evals.import_browser --all`).
  """
  def browser_benches do
    r = fn f -> Path.join(@browser_results, f) end
    # the eval expansion (2026-11-30, waves x1..x3): the added pages, a few
    # per fresh browser; sorted so a later wave wins for a page
    waves = fn glob -> glob |> r.() |> Path.wildcard() |> Enum.sort() end

    [
      %{
        pipeline: "browser-lighton3-1b",
        read: %{"mode" => "page", "max_side" => 1024},
        files:
          [
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1024_full50.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1024_added28.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1024_el2.json")
          ] ++ waves.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1024_x*_1b1024_*.json")
      },
      %{
        pipeline: "browser-lighton3-1b",
        read: %{"mode" => "page", "max_side" => 1540},
        files:
          [
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_full50.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_added28.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_added28b.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_el2.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_el2b.json")
          ] ++ waves.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_x*_1b1540_*.json")
      },
      %{
        pipeline: "browser-lighton3-1b",
        read: %{"mode" => "regions", "max_side" => 1540, "page_max_side" => 1024},
        files: [
          r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_regions1540_cap1m_full50.json"),
          r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_regions1540_added28.json"),
          r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_regions1540_added28b.json"),
          r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_regions1540_el2.json")
        ]
      },
      # dense pages run past the default 2048 output tokens; 8192 lets them finish
      %{
        pipeline: "browser-lighton3-1b",
        read: %{"mode" => "page", "max_side" => 1540, "max_new_tokens" => 8192},
        files:
          [
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_tok8k.json"),
            r.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_tok8k_b.json")
          ] ++ waves.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_x*_1b1540tok8k_*.json")
      },
      # LightOnOCR-3's "grounding" prompt (a box per block), every eval page
      # (2026-12-04, one per fresh browser): without it the proposal can't
      # see the read approved for English and Spanish print, and approving
      # a proposal dropped it
      %{
        pipeline: "browser-lighton3-1b",
        read: %{"mode" => "page", "max_side" => 1540, "prompt" => "grounding"},
        files: waves.("ocr_LightOnOCR-3-1B-ONNX_webgpu_q4_1540_grounding_[0-9]*.json")
      },
      %{
        pipeline: "browser-lighton3-4b",
        read: %{"mode" => "page", "max_side" => 1024},
        files:
          [
            r.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_full50.json"),
            r.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_zh_tables.json"),
            r.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_added28.json"),
            r.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_added28b.json"),
            r.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_el2.json")
          ] ++ waves.("ocr_LightOnOCR-3-4B-ONNX_webgpu_q4_1024_x*_4b1024_*.json")
      },
      %{
        pipeline: "browser-chandra2",
        read: %{"mode" => "page", "max_side" => 1540, "max_pixels" => 1_200_000},
        files: [
          r.("ocr_chandra-ocr-2-ONNX_webgpu_q4_1540_he_1200k.json"),
          r.("ocr_chandra-ocr-2-ONNX_webgpu_q4_1540_el.json")
        ]
      },
      %{
        pipeline: "browser-nemotron",
        read: %{"mode" => "page", "max_side" => 2048},
        # the full eval set (the run hit the bench's 30 min limit after 26
        # pages; _b is the rest plus the 6 monotonic Greek pages added after)
        files:
          [
            r.("ocr_Nemotron-3.5-Parse-ONNX_webgpu_q4_0_all.json"),
            r.("ocr_Nemotron-3.5-Parse-ONNX_webgpu_q4_0_all_b.json")
          ] ++ waves.("ocr_Nemotron-3.5-Parse-ONNX_webgpu_q4_0_x*_nemo_*.json")
      },
      # the full eval set (2026-11-29), run a few pages per fresh browser
      # because RSS grows per page; later files win for a page. el_tok8k
      # supplies the leaflet (14338316_001), which loops to 8192 tokens and
      # outgrows the memory guard; _failed records the one page the WebGPU
      # runtime can't read (a buffer-download error, even alone)
      %{
        pipeline: "browser-chandra2",
        read: %{
          "mode" => "page",
          "max_side" => 1540,
          "max_pixels" => 1_200_000,
          "max_new_tokens" => 8192
        },
        files:
          [
            "el",
            "el_tok8k",
            "hw_tok8k",
            for(n <- 1..5, do: "all_tok8k_c0#{n}"),
            for(n <- 1..16, do: "all_tok8k_d" <> String.pad_leading("#{n}", 2, "0")),
            for(n <- 1..6, do: "all_tok8k_e0#{n}"),
            "all_tok8k_failed"
          ]
          |> List.flatten()
          |> Enum.map(&r.("ocr_chandra-ocr-2-ONNX_webgpu_q4_1540_#{&1}.json"))
      },
      # 2.6 MP: the decoder returns last-token logits
      # (model_server/scripts/last_token_logits.py), so prefill no longer
      # downloads a multi-GB logits buffer; above ~2.6 MP the vision encoder
      # overruns the wasm heap. With the DRY sampler the worker now uses
      # (2026-12-02, every eval page, one per fresh browser); it replaces
      # the pre-DRY hw26/all26/ch26 runs, which looped on Arabic manuscripts
      %{
        pipeline: "browser-chandra2",
        read: %{
          "mode" => "page",
          "max_side" => 2000,
          "max_pixels" => 2_600_000,
          "max_new_tokens" => 8192
        },
        files:
          r
          |> then(& &1.("ocr_chandra-ocr-2-ONNX_webgpu_q4_2000_dry26_*.json"))
          |> Path.wildcard()
          |> Enum.sort()
      },
      # the same read without DRY: the pre-DRY runs (2026-11-29..12-01, run
      # 166 on), for the cells where DRY's penalty hurts (tables and tables of
      # contents, whose rows legitimately repeat)
      %{
        pipeline: "browser-chandra2",
        read: %{
          "mode" => "page",
          "max_side" => 2000,
          "max_pixels" => 2_600_000,
          "max_new_tokens" => 8192,
          "dry" => false
        },
        files:
          r
          |> then(& &1.("ocr_chandra-ocr-2-ONNX_webgpu_q4_2000_{hw26,all26,x*_ch26}_*.json"))
          |> Path.wildcard()
          |> Enum.sort()
      },
      # Kraken (blla + PP-OCRv6 medium, browser_worker/kraken.js) on every
      # eval page at 2000 px (2026-12-01), 25 pages per browser; all_b* reran
      # the pages an empty-line bug cut short in all_*
      %{
        pipeline: "browser-kraken-ppocr",
        read: %{"mode" => "page", "max_side" => 2000},
        files:
          r
          |> then(& &1.("ocr_kraken-ppocrv6-medium-ONNX_webgpu_fp32_2000_all_*.json"))
          |> Path.wildcard()
          |> Enum.sort()
      }
    ]
  end

  # ---------------------------------------------------------------- cells

  @doc """
  The kinds of page, in match order. `default` is the hand-made choice
  (`accurate`, `volunteer`, `read`), used when the approved table has no entry.
  `bar` overrides how close a browser model must be (Hebrew print: Chandra 2
  in a browser is the best a browser does, 0.054 vs 0.033, and was accepted).
  """
  def cells do
    p1024 = %{"mode" => "page", "max_side" => 1024}
    p1540 = %{"mode" => "page", "max_side" => 1540}
    greek_regions = %{"mode" => "regions", "max_side" => 1540, "page_max_side" => 1024}

    [
      cell(
        "hebrew-manuscript",
        "Hebrew manuscript",
        ~w(geniza geniza_partial med_hebrew),
        fn a -> :hebrew in a.scripts and (ms?(a) or hw?(a)) end,
        "genizah-v21b"
      ),
      cell(
        "hebrew-print",
        "Hebrew print",
        ~w(he_print),
        fn a -> only?(a.scripts, :hebrew) and a.material == "printed" and not table?(a) end,
        "chandra-page",
        "browser-chandra2",
        %{
          "mode" => "page",
          "max_side" => 2000,
          "max_pixels" => 2_600_000,
          "max_new_tokens" => 8192
        },
        bar: 0.025
      ),
      cell(
        "hebrew-other",
        "Hebrew typescript or table",
        ~w(he_other),
        fn a -> :hebrew in a.scripts end,
        "chandra-page"
      ),
      cell(
        "chinese-table",
        "Chinese table",
        ~w(table_zh),
        &chinese_table?/1,
        "chandra-page",
        "browser-lighton3-4b",
        p1024
      ),
      cell(
        "chinese-toc",
        "Chinese table of contents",
        ~w(zh_toc),
        fn a -> :han in a.scripts and table?(a) end,
        "ovis"
      ),
      cell(
        "cjk-woodblock",
        "Woodblock print",
        ~w(ja_woodblock zh_woodblock),
        fn a -> cjk?(a) and a.material == "woodblock" and not table?(a) end,
        "ovis",
        "browser-lighton3-4b",
        p1024
      ),
      cell("cjk-other", "Chinese/Japanese", ~w(zh_print ja_print ko_print), &cjk?/1, "ovis"),
      cell(
        "arabic-manuscript",
        "Arabic-script manuscript",
        ~w(ar_manuscript),
        fn a -> :arabic in a.scripts and ms?(a) end,
        "chandra-page"
      ),
      cell(
        "arabic-other",
        "Arabic-script print/typescript",
        ~w(ur_print ar_print fa_print),
        fn a -> :arabic in a.scripts end,
        "chandra-page"
      ),
      cell(
        "spanish-table",
        "Spanish print table",
        ~w(table_es),
        fn a -> latin_print?(a) and spanish?(a) and table?(a) end,
        "lighton4b",
        "browser-lighton3-1b",
        p1540
      ),
      # a handwritten table (a lending-library card, a ledger) reads as
      # handwriting: the table route's models read print
      cell(
        "table",
        "Table or table of contents",
        ~w(table_en),
        fn a -> table?(a) and not hw?(a) end,
        "lighton4b"
      ),
      cell(
        "typescript",
        "Typescript",
        # plain and annotated typescript: the router can't tell them apart
        ~w(en_typescript en_typescript_annotated),
        fn a -> a.material == "typewritten" end,
        "lighton4b"
      ),
      cell("handwriting", "Modern handwriting", ~w(en_handwriting), &hw?/1, "chandra-page"),
      cell(
        "latin-manuscript",
        "Latin manuscript",
        ~w(med_latin),
        fn a -> a.scripts == [:latin] and ms?(a) and latin_lang?(a) end,
        "chandra-page",
        "browser-lighton3-1b",
        p1540
      ),
      cell("manuscript", "Manuscript", ~w(med_enm med_greek med_vern), &ms?/1, "chandra-page"),
      cell(
        "english-print",
        "English print",
        ~w(en_print en_pamphlet),
        fn a -> latin_print?(a) and english?(a) end,
        "chandra-page",
        "browser-lighton3-1b",
        p1024
      ),
      cell(
        "spanish-print",
        "Spanish print",
        ~w(es_pamphlet es_ephemera es_poster es_print),
        fn a -> latin_print?(a) and spanish?(a) end,
        "chandra-page",
        "browser-lighton3-1b",
        p1540
      ),
      cell(
        "cyrillic-print",
        "Cyrillic print",
        ~w(ru_print),
        fn a -> only?(a.scripts, :cyrillic) and a.material == "printed" end,
        "chandra-page",
        "browser-lighton3-1b",
        p1540
      ),
      # Greek splits by spelling system (GlamScribe.GreekOrthography, from the
      # catalog): browser models read monotonic Greek but not polytonic
      cell(
        "greek-monotonic",
        "Greek print, monotonic",
        ~w(el_print),
        fn a -> greek_print?(a) and a[:orthography] == "monotonic" end,
        "chandra-page",
        "browser-lighton3-1b",
        greek_regions,
        pages: &(orthography(&1) == "monotonic")
      ),
      cell(
        "greek-polytonic",
        "Greek print, polytonic or undated",
        ~w(el_print),
        &greek_print?/1,
        "chandra-page",
        "browser-lighton3-1b",
        greek_regions,
        pages: &(orthography(&1) != "monotonic")
      ),
      cell("print", "Print", ~w(eu_print), fn a -> a.material == "printed" end, "chandra-page"),
      cell("other", "Unclassified", [], fn _ -> true end, "chandra-page")
    ]
  end

  defp cell(id, title, evidence, match, accurate, volunteer \\ nil, read \\ nil, opts \\ []) do
    %{
      id: id,
      title: title,
      evidence: evidence,
      match: match,
      bar: Keyword.get(opts, :bar, @bar),
      # which of the categories' eval pages are evidence (default: all)
      pages: Keyword.get(opts, :pages, fn _ -> true end),
      default: %{
        "accurate" => accurate,
        "accurate_read" => nil,
        "volunteer" => volunteer || accurate,
        "read" => read
      }
    }
  end

  @doc "The first cell whose predicate matches the page attributes."
  def cell_for(attrs), do: Enum.find(cells(), & &1.match.(attrs))

  # ---------------------------------------------------------------- choosing

  @doc """
  `{pipeline, reason, read | nil}` for page attributes (as `PageRouter.decide/4`
  builds them) under `:accurate` or `:volunteer`, from the approved table.
  """
  def choose(attrs, profile) when profile in [:accurate, :volunteer] do
    c = cell_for(attrs)
    choice = Map.merge(c.default, Map.get(approved(), c.id, %{}))

    case profile do
      :accurate -> route(c, choice["accurate"], choice["accurate_read"])
      :volunteer -> route(c, browser_choice(choice["volunteer"], choice["read"]))
    end
  end

  # volunteers read in browsers only: a native pick (an approval from
  # before that, or a cell with no browser evidence) becomes its browser
  # copy, read the way the table usually reads it
  defp browser_choice(p, read) do
    if browser?(p) do
      {p, read}
    else
      b = browser_copy(p)
      {b, usual_read(b)}
    end
  end

  @fallback_browser "browser-chandra2"

  @doc """
  What a volunteer's browser runs for `pipeline`: itself if it's a browser
  pipeline, else the same model's browser copy, else Chandra 2.

      iex> GlamScribe.RoutingPolicy.browser_copy("lighton4b")
      "browser-lighton3-4b"
      iex> GlamScribe.RoutingPolicy.browser_copy("ovis")
      "browser-chandra2"
      iex> GlamScribe.RoutingPolicy.browser_copy("browser-nemotron")
      "browser-nemotron"
  """
  def browser_copy(pipeline) do
    if browser?(pipeline), do: pipeline, else: @same_model[pipeline] || @fallback_browser
  end

  defp route(c, {p, read}), do: route(c, p, read)

  defp route(c, p, read) do
    if browser?(p),
      do: {p, "#{c.title} (#{browser_label(p)} in a browser#{read_note(read)})", read},
      else: {p, c.title, nil}
  end

  defp browser_label("browser-lighton3-1b"), do: "LightOn 3 1B"
  defp browser_label("browser-lighton3-4b"), do: "LightOn 3 4B"
  defp browser_label("browser-chandra2"), do: "Chandra 2"
  defp browser_label("browser-nemotron"), do: "Nemotron Parse"
  defp browser_label("browser-kraken-ppocr"), do: "Kraken PP-OCRv6"
  defp browser_label(p), do: p

  @doc false
  def read_note(%{"dry" => false} = read),
    do: read_note(Map.delete(read, "dry")) <> ", without the repetition penalty"

  def read_note(%{"max_new_tokens" => n} = read),
    do: read_note(Map.delete(read, "max_new_tokens")) <> ", up to #{n} tokens"

  def read_note(%{"mode" => "regions"}), do: ", region by region"
  def read_note(%{"max_pixels" => px}), do: ", #{Float.round(px / 1_000_000, 1)} MP"
  def read_note(%{"max_side" => 1024}), do: ""
  def read_note(%{"max_side" => s}), do: ", #{s} px"
  def read_note(_), do: ""

  # ---------------------------------------------------------------- approved table
  #
  # Baseline: priv/routing/approved.json, checked in and shipped with the code
  # (read-only at runtime, so it works inside a release or container).
  # Approvals: rows in `routing_approvals`; the latest per cell is in force.

  @doc "Path of the baseline table (app env `:routing_approved` overrides, for tests)."
  def approved_path,
    do:
      Application.get_env(
        :glam_scribe,
        :routing_approved,
        Application.app_dir(:glam_scribe, "priv/routing/approved.json")
      )

  @doc """
  The choices in force, `%{cell id => %{"accurate", "volunteer", "read",
  "approved_by", "approved_at", ...}}`: per cell, the later of the baseline
  file's entry and the latest approval in the database (a choice edited into
  the file after an approval, as the grounding prompt was, wins over it). Cached per node for
  `:routing_cache_ms` (default 30 s); approving clears the cache.
  """
  def approved do
    ttl = Application.get_env(:glam_scribe, :routing_cache_ms, 30_000)
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(__MODULE__, nil) do
      {at, table} when now - at < ttl ->
        table

      _ ->
        table = latest(baseline(), db_approvals())
        if ttl > 0, do: :persistent_term.put(__MODULE__, {now, table})
        table
    end
  end

  @doc false
  def invalidate, do: :persistent_term.erase(__MODULE__)

  @doc """
  The read options `pipeline` is given most often in the approved routing
  `table` (its volunteer and accurate choices), or nil when no cell picks
  it with any. A page an operator sends to a browser pipeline reads like
  that, not with the browser's defaults.

      iex> table = %{
      ...>   "a" => %{"volunteer" => "browser-x", "read" => %{"max_side" => 2000}},
      ...>   "b" => %{"volunteer" => "browser-x", "read" => %{"max_side" => 2000},
      ...>            "accurate" => "browser-x", "accurate_read" => %{"max_side" => 1024}},
      ...>   "c" => %{"volunteer" => "tesseract", "read" => nil}
      ...> }
      iex> GlamScribe.RoutingPolicy.usual_read("browser-x", table)
      %{"max_side" => 2000}
      iex> GlamScribe.RoutingPolicy.usual_read("tesseract", table)
      nil
  """
  def usual_read(pipeline, table \\ approved()) do
    table
    |> Map.values()
    |> Enum.flat_map(fn c ->
      [{c["volunteer"], c["read"]}, {c["accurate"], c["accurate_read"]}]
    end)
    |> Enum.filter(fn {p, read} -> p == pipeline and is_map(read) and read != %{} end)
    |> Enum.frequencies_by(&elem(&1, 1))
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
    |> case do
      nil -> nil
      {read, _} -> read
    end
  end

  defp baseline do
    case File.read(approved_path()) do
      {:ok, json} -> json |> Jason.decode!() |> Map.get("cells", %{})
      _ -> %{}
    end
  end

  @doc """
  Per cell, the later of a `baseline` entry and a `db` approval, by
  `"approved_at"` (a baseline entry without one gives way).

      iex> base = %{"a" => %{"read" => "file", "approved_at" => "2026-12-04T23:00:00Z"},
      ...>          "b" => %{"read" => "file", "approved_at" => "2026-12-01T00:00:00Z"},
      ...>          "c" => %{"read" => "file"},
      ...>          "d" => %{"read" => "file", "approved_at" => "yesterday"}}
      iex> db = %{"a" => %{"read" => "db", "approved_at" => "2026-12-02T06:18:26Z"},
      ...>        "b" => %{"read" => "db", "approved_at" => "2026-12-02T06:18:26Z"},
      ...>        "c" => %{"read" => "db", "approved_at" => "2026-12-02T06:18:26Z"},
      ...>        "d" => %{"read" => "db", "approved_at" => "2026-12-02T06:18:26Z"}}
      iex> GlamScribe.RoutingPolicy.latest(base, db) |> Map.new(fn {k, v} -> {k, v["read"]} end)
      %{"a" => "file", "b" => "db", "c" => "db", "d" => "db"}
  """
  def latest(baseline, db) do
    Map.merge(baseline, db, fn _cell, file, row ->
      if later?(file["approved_at"], row["approved_at"]), do: file, else: row
    end)
  end

  defp later?(nil, _), do: false

  defp later?(a, b) do
    with {:ok, a, _} <- DateTime.from_iso8601(a),
         {:ok, b, _} <- DateTime.from_iso8601(b) do
      DateTime.compare(a, b) == :gt
    else
      _ -> false
    end
  end

  defp db_approvals do
    from(a in GlamScribe.Routing.Approval, order_by: [asc: a.inserted_at, asc: a.id])
    |> Repo.all()
    |> Map.new(fn a ->
      {a.cell_id,
       %{
         "accurate" => a.accurate,
         "accurate_read" => a.accurate_read,
         "volunteer" => a.volunteer,
         "read" => a.read,
         "evidence" => a.evidence,
         "approved_by" => a.approved_by,
         "approved_at" =>
           a.inserted_at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()
       }}
    end)
  rescue
    # a process without a database connection (unit tests): the baseline
    DBConnection.OwnershipError -> %{}
  end

  @doc "Every approval for a cell, newest first (the history behind the choice in force)."
  def history(cell_id) do
    Repo.all(
      from a in GlamScribe.Routing.Approval,
        where: a.cell_id == ^cell_id,
        order_by: [desc: a.inserted_at, desc: a.id]
    )
  end

  @doc """
  Approve the proposals for `cell_ids` (or `:all` changed cells): each becomes
  a row in `routing_approvals`, with the evidence behind it, and is in force
  at once. Returns the ids approved. `proposals` defaults to `propose/0`.
  """
  def approve(cell_ids, by \\ "unknown", proposals \\ nil) do
    proposals = proposals || propose()

    picked =
      Enum.filter(proposals, fn p ->
        p.proposed && p.changed? && (cell_ids == :all or p.cell.id in cell_ids)
      end)

    Repo.transaction(fn ->
      for p <- picked do
        Repo.insert!(%GlamScribe.Routing.Approval{
          cell_id: p.cell.id,
          accurate: p.proposed["accurate"],
          accurate_read: p.proposed["accurate_read"],
          volunteer: p.proposed["volunteer"],
          read: p.proposed["read"],
          evidence: %{
            "pages" => p.pages,
            "accurate_cer_w" => p.proposed["accurate_cer_w"],
            "volunteer_cer_w" => p.proposed["volunteer_cer_w"],
            "flags" => p.flags
          },
          approved_by: by
        })
      end
    end)

    invalidate()
    # every machine's cache, not just this one's
    GlamScribe.Cluster.on_others(__MODULE__, :invalidate, [])
    # pages already sorted, not yet read, follow the new choices
    if picked != [], do: GlamScribe.Reroute.after_approval()

    Enum.map(picked, & &1.cell.id)
  end

  @doc """
  Write the choices in force to `path` as a baseline file (cells in match
  order, for readable diffs): `mix ocr.routing export` to fold database
  approvals into the checked-in baseline for review in git.
  """
  def export(path, table \\ approved()) do
    File.mkdir_p!(Path.dirname(path))
    # every cell, so the file is a complete baseline
    ordered = for c <- cells(), do: {c.id, Map.get(table, c.id, c.default)}

    json =
      Jason.encode_to_iodata!(
        %{
          "cells" => Jason.OrderedObject.new(ordered),
          "note" => "approved routing choices; see GlamScribe.RoutingPolicy"
        },
        pretty: true
      )

    File.write!(path, [json, "\n"])
    :ok
  end

  # ---------------------------------------------------------------- evidence

  @alias_of for {canonical, aliases} <- @measured_by,
                {name, layout} <- aliases,
                into: %{},
                do: {{name, layout}, canonical}

  @doc """
  The routing candidate an eval run of `pipeline` with `config` measures,
  `{pipeline, read}` (`read` nil off the browser), or nil when the routing
  doesn't weigh it.
  """
  def candidate(pipeline, config) do
    config = config || %{}

    cond do
      config["browser"] -> {pipeline, config["read"]}
      c = @alias_of[{pipeline, config["layout"] != false}] -> {c, nil}
      true -> nil
    end
  end

  @doc """
  Per-page eval results for every routable candidate:
  `%{candidate => %{page_key => {cer, ref_chars}}}`. A candidate is
  `{pipeline, read}` (`read` nil for non-browser pipelines). For each, the
  latest valid result per page across the runs that measure it.
  """
  def evidence do
    runs =
      Repo.all(
        from r in Run,
          # a run is marked bad with "INVALID" in its notes; strpos is
          # case-sensitive ("invalid" in an ordinary note must not drop a run)
          where:
            r.status == "done" and
              (is_nil(r.notes) or fragment("strpos(?, 'INVALID') = 0", r.notes)),
          select: %{id: r.id, pipeline: r.pipeline, config: r.config}
      )

    by_run = for r <- runs, c = candidate(r.pipeline, r.config), into: %{}, do: {r.id, c}

    Repo.all(
      from e in Result,
        where: e.eval_run_id in ^Map.keys(by_run),
        select: {e.eval_run_id, e.page_key, e.cer, e.stats}
    )
    |> Enum.group_by(fn {run_id, page, _, _} -> {by_run[run_id], page} end)
    |> Enum.reduce(%{}, fn {{cand, page}, rows}, acc ->
      {_, _, cer, stats} = Enum.max_by(rows, &elem(&1, 0))
      n = (stats || %{})["ref_chars"] || 1
      Map.update(acc, cand, %{page => {cer, n}}, &Map.put(&1, page, {cer, n}))
    end)
  end

  # ---------------------------------------------------------------- proposals

  @doc """
  For every cell: `%{cell, approved, proposed, native, browser, pages,
  flags, changed?}`. `native` / `browser` are the ranked candidates
  (`%{candidate, cer_w}`) measured on all the cell's pages; `proposed` is nil
  for cells without eval evidence (they keep their approved/default choice).
  """
  def propose(ev \\ evidence(), eval_pages \\ GlamScribe.Evals.pages()) do
    pages = eval_pages |> Enum.filter(& &1.ground_truth) |> Enum.group_by(& &1.category)

    table = approved()

    for c <- cells() do
      ids =
        c.evidence
        |> Enum.flat_map(&Map.get(pages, &1, []))
        |> Enum.filter(c.pages)
        |> Enum.map(& &1.id)

      current =
        Map.merge(c.default, Map.take(Map.get(table, c.id, %{}), @choice_keys))

      ranked =
        for {cand, by_page} <- ev, ids != [], Enum.all?(ids, &Map.has_key?(by_page, &1)) do
          %{candidate: cand, cer_w: cer_w(Enum.map(ids, &by_page[&1]))}
        end
        |> Enum.sort_by(& &1.cer_w)

      {browser, native} = Enum.split_with(ranked, fn %{candidate: {p, _}} -> browser?(p) end)
      proposed = pick(ranked, browser, native, c.bar)

      flags =
        [
          (length(ids) < @min_pages and ids != []) && "only #{length(ids)} eval page(s)",
          dominant_page(ids, ev),
          close?(ranked) && "the two most accurate are within 0.01 of each other",
          proposed && twin_note(proposed, ranked, native, c.bar),
          proposed && cheaper_note(browser, proposed),
          proposed && boxes_note(browser, proposed),
          proposed && native_note(proposed, browser),
          proposed && close_bar?(browser, ranked, c.bar) && "browser call within 0.005 of the bar",
          ids == [] && "no eval pages for this kind of page"
        ]
        |> Enum.filter(& &1)

      %{
        cell: c,
        approved: current,
        proposed: proposed,
        native: native,
        browser: browser,
        pages: length(ids),
        flags: flags,
        changed?:
          proposed != nil and
            Map.take(proposed, @choice_keys) != Map.take(current, @choice_keys)
      }
    end
  end

  # character-weighted CER lets one long page decide a cell: say so
  defp dominant_page(ids, ev) do
    sizes =
      for id <- ids,
          n = Enum.find_value(ev, fn {_, by_page} -> with {_, n} <- by_page[id], do: n end),
          do: {id, n}

    total = sizes |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    case Enum.max_by(sizes, &elem(&1, 1), fn -> nil end) do
      {id, n} when length(sizes) > 1 and total > 0 and n / total > 0.5 ->
        "#{id} is #{round(100 * n / total)}% of these pages' text, so it decides the call"

      _ ->
        false
    end
  end

  defp cer_w(rows) do
    {e, n} = Enum.reduce(rows, {0, 0}, fn {cer, n}, {e, t} -> {e + cer * n, t + n} end)
    if n == 0, do: 0.0, else: Float.round(e / n, 4)
  end

  # `ranked` (all candidates), `browser` and `native` are sorted by cer_w;
  # see the moduledoc for the rule
  defp pick([], _, _, _), do: nil

  defp pick([best | _], browser, native, bar) do
    twin = twin(native)

    within = fn margin, twin_margin ->
      &(&1.cer_w <= cutoff(best, if(elem(&1.candidate, 0) == twin, do: twin_margin, else: margin)))
    end

    acc = Enum.find(browser, within.(@near, bar)) || best
    near = browser |> Enum.filter(within.(bar, 2 * bar)) |> cheapest_near()
    # volunteers read in browsers only: with none within the bar, the most
    # accurate browser read (none measured: the native pick, which
    # `choose/2` turns into its browser copy)
    vol = near || List.first(browser) || acc

    %{
      "accurate" => elem(acc.candidate, 0),
      "accurate_read" => elem(acc.candidate, 1),
      "accurate_cer_w" => acc.cer_w,
      "volunteer" => elem(vol.candidate, 0),
      "read" => elem(vol.candidate, 1),
      "volunteer_cer_w" => vol.cer_w,
      "volunteer_near?" => near != nil
    }
  end

  # cer_w is rounded to 4 places; so is the cutoff, so 0.02 + 0.005 is 0.025
  defp cutoff(best, margin), do: Float.round(best.cer_w + margin, 4)

  # the browser copy of the best native model's
  defp twin([%{candidate: {p, nil}} | _]), do: @same_model[p]
  defp twin(_), do: nil

  # `eligible` is sorted by cer_w: of those within @near of the best, the
  # one most volunteers can run, then a read that boxes its blocks
  # (`boxes?/1`), then the more accurate
  defp cheapest_near([]), do: nil

  defp cheapest_near([top | _] = eligible) do
    eligible
    |> Enum.filter(&(&1.cer_w <= cutoff(top, @near)))
    |> Enum.min_by(fn %{candidate: {p, read}, cer_w: cer} ->
      {browser_cost(p), if(boxes?(read), do: 0, else: 1), cer}
    end)
  end

  # a read that reports a box per block (LightOnOCR-3's "grounding" prompt):
  # the page's sections, placed on it, which a plain reading lacks
  defp boxes?(%{"prompt" => "grounding"}), do: true
  defp boxes?(_), do: false

  # say when a read that boxes its blocks was preferred to a more accurate one
  defp boxes_note([top | _], %{"read" => read, "volunteer_cer_w" => cer}) do
    boxes?(read) and cer > top.cer_w and
      "the grounding read (a box per block) preferred to the slightly more accurate plain one (#{cer} vs #{top.cer_w})"
  end

  defp boxes_note(_, _), do: false

  # say when a cheaper browser model was preferred to a more accurate one
  defp cheaper_note([top | _], %{"volunteer" => vol, "volunteer_cer_w" => cer}) do
    {best_p, _} = top.candidate

    how = if cer == top.cer_w, do: "the equally accurate", else: "the slightly more accurate"

    best_p != vol and browser?(vol) and
      "#{vol} preferred to #{how} #{best_p} (#{cer} vs #{top.cer_w}): more volunteers can run it"
  end

  defp cheaper_note(_, _), do: false

  # say when a pick got in only on the browser copy's wider margin
  defp twin_note(proposed, [best | _], [%{candidate: {native_p, _}} | _] = native, bar) do
    twin = twin(native)

    picked =
      for {key, margin} <- [{"accurate", @near}, {"volunteer", bar}],
          twin != nil and proposed[key] == twin,
          proposed[key <> "_cer_w"] > cutoff(best, margin),
          uniq: true,
          do: proposed[key <> "_cer_w"]

    picked != [] &&
      "#{twin} (the browser copy of #{native_p}) let in on a wider margin: #{hd(picked)} vs #{best.cer_w}"
  end

  defp twin_note(_, _, [], _), do: false

  # say when no browser read is near the best (volunteers get the most
  # accurate one anyway), or none was measured
  defp native_note(%{"volunteer_near?" => true}, _), do: false

  defp native_note(%{"volunteer" => vol, "volunteer_cer_w" => cer} = p, [_ | _]),
    do:
      "no browser read is near #{p["accurate"]} (#{p["accurate_cer_w"]}): volunteers get the most accurate, #{vol} at #{cer}"

  defp native_note(%{"volunteer" => vol}, []),
    do: "no browser read measured: volunteers get #{browser_copy(vol)}"

  defp close?([a, b | _]), do: b.cer_w - a.cer_w < 0.01
  defp close?(_), do: false

  defp close_bar?([b | _], [best | _], bar),
    do: b != best and abs(b.cer_w - (best.cer_w + bar)) < 0.005

  defp close_bar?(_, _, _), do: false

  defp browser?(p), do: String.starts_with?(p, "browser-")

  # ---------------------------------------------------------------- predicates

  defp table?(a), do: a.layout == "table_or_toc"
  defp ms?(a), do: a.material == "manuscript_premodern"
  defp hw?(a), do: a.material in ["handwritten_modern", "mixed_form"]
  defp cjk?(a), do: :han in a.scripts or :kana in a.scripts
  defp latin_print?(a), do: a.scripts == [:latin] and a.material == "printed"

  # Chinese (not Japanese) and a table, or table-or-TOC that PP-DocLayoutV3
  # couldn't call (tables are the likelier kind, and the cheaper mistake)
  defp chinese_table?(a),
    do: table?(a) and :han in a.scripts and :kana not in a.scripts and a[:table_kind] != "toc"

  # the script, possibly alongside Latin (e.g. "Russian; English")
  defp only?(scripts, script), do: script in scripts and scripts -- [script, :latin] == []

  defp english?(a), do: lang?(a, ~r/\bEnglish\b/i)
  defp spanish?(a), do: lang?(a, ~r/\b(Spanish|Español)\b/i)
  defp latin_lang?(a), do: lang?(a, ~r/\bLatin\b/i)
  defp greek_print?(a), do: only?(a.scripts, :greek) and a.material == "printed"

  # an eval page's orthography, from its catalog record as a real item's would be
  defp orthography(page) do
    %{language: l, metadata: md} = GlamScribe.Evals.catalog(page)
    GlamScribe.GreekOrthography.of(md, l)
  end

  defp lang?(a, re), do: is_binary(a[:language]) and a.language =~ re
end
