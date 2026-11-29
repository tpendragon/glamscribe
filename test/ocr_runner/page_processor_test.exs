defmodule OcrRunner.PageProcessorHelpersTest do
  use ExUnit.Case, async: true

  alias OcrRunner.PageProcessor
  doctest PageProcessor, only: [nemotron_regions: 3]

  describe "clean/1" do
    test "strips code fences with or without a language" do
      assert PageProcessor.clean("```\nhello\n```") == "hello"
      assert PageProcessor.clean("```markdown\nline 1\nline 2\n```") == "line 1\nline 2"
      assert PageProcessor.clean("  ```html\n<p>x</p>\n```  \n") == "<p>x</p>"
    end

    test "leaves inner fences and plain text alone" do
      assert PageProcessor.clean("  plain  ") == "plain"
      assert PageProcessor.clean("a\n```\ncode\n```\nb") == "a\n```\ncode\n```\nb"
    end
  end

  describe "trim_repetition/1" do
    test "cuts a runaway down to one occurrence" do
      assert PageProcessor.trim_repetition("abc " <> String.duplicate("la", 20) <> " end") ==
               "abc la end"

      assert PageProcessor.trim_repetition("Text " <> String.duplicate("xxk", 60)) == "Text xxk"
    end

    test "fewer than 8 repeats is untouched" do
      s = "ha" <> String.duplicate("ha", 6)
      assert PageProcessor.trim_repetition(s) == s
      assert PageProcessor.trim_repetition("normal prose.") == "normal prose."
    end
  end

  describe "page_confidence/1" do
    defp att(tier, conf), do: %{tier: tier, confidence: conf}
    defp c(m, lr, n), do: %{mean_logprob: m, low_rate: lr, n: n}

    test "token-weighted average over the kept attempts" do
      regions = [
        %{tier: 1, attempts: [att(1, c(-0.1, 0.0, 10))]},
        # tier-2 attempt was kept: tier-1 confidence must be ignored
        %{tier: 2, attempts: [att(1, c(-5.0, 1.0, 100)), att(2, c(-0.4, 0.5, 30))]}
      ]

      assert PageProcessor.page_confidence(regions) == %{
               mean_logprob: Float.round((-0.1 * 10 + -0.4 * 30) / 40, 4),
               low_rate: Float.round(0.5 * 30 / 40, 4),
               n: 40
             }
    end

    test "regions without attempts/confidence are skipped; nothing → nil" do
      assert PageProcessor.page_confidence([]) == nil
      assert PageProcessor.page_confidence([%{tier: nil, attempts: []}, %{tier: 1}]) == nil
      assert PageProcessor.page_confidence([%{tier: 1, attempts: [att(1, nil)]}]) == nil
      assert PageProcessor.page_confidence([%{tier: 1, attempts: [%{tier: 1}]}]) == nil

      assert %{n: 5} =
               PageProcessor.page_confidence([
                 %{tier: 1, attempts: [att(1, nil)]},
                 %{tier: 1, attempts: [att(1, c(-0.2, 0.2, 5))]}
               ])
    end
  end
end

defmodule OcrRunner.PageProcessorProcessTest do
  @moduledoc """
  Drives `PageProcessor.process/3` end-to-end against stubbed IIIF, layout
  and model servers. This is the only public path to the private
  postprocessors (:html, :nemotron, default) and to tier escalation.
  """
  use ExUnit.Case, async: false
  use OcrRunner.HTTPStub

  import ExUnit.CaptureLog
  alias OcrRunner.{HTTPStub, PageProcessor}

  @svc "https://iiif.invalid/iiif/2/page"
  # full-res page is 2x the working-size layout image
  @page %{image_service: @svc, width: 2000, height: 4000}

  defp model(name, extra) do
    Map.merge(
      %{
        name: name,
        backend: :openai,
        url: "http://ocr.invalid",
        model: name,
        mode: :region,
        prompt: "OCR",
        logprobs: false
      },
      extra
    )
  end

  setup do
    models = %{
      "t-plain" => model("t-plain", %{prompts: %{table: "TABLE PROMPT"}}),
      "t-html" => model("t-html", %{postprocess: :html}),
      "t-nemo" => model("t-nemo", %{postprocess: :nemotron}),
      "t-dots" => model("t-dots", %{postprocess: :dots_layout}),
      "t-lighton" => model("t-lighton", %{postprocess: :lighton}),
      "t-bad" => model("t-bad", %{}),
      "t-conf" => model("t-conf", %{logprobs: true, confidence_threshold: 0.08}),
      "t-page" => model("t-page", %{mode: :page}),
      "t-script" =>
        model("t-script", %{
          mode: :page,
          model_for: %{latin: "lat", japanese: "jpn", default: "def"}
        })
    }

    pipelines = %{
      "t-plain" => ["t-plain"],
      "t-html" => ["t-html"],
      "t-nemo" => ["t-nemo"],
      "t-dots" => ["t-dots"],
      "t-lighton" => ["t-lighton"],
      # the routed pipelines "auto" picks below
      "nemotron-page" => ["t-plain"],
      "chandra-page" => ["t-plain"],
      "lighton4b" => ["t-html"],
      "t-bad>plain" => ["t-bad", "t-plain"],
      "t-bad>bad" => ["t-bad", "t-bad"],
      "t-conf>plain" => ["t-conf", "t-plain"],
      "t-page>plain" => ["t-page", "t-plain"],
      "t-page" => ["t-page"],
      "t-script" => ["t-script"]
    }

    prev =
      {Application.get_env(:ocr_runner, :models), Application.get_env(:ocr_runner, :pipelines)}

    Application.put_env(:ocr_runner, :models, models)
    Application.put_env(:ocr_runner, :pipelines, pipelines)

    on_exit(fn ->
      {m, p} = prev

      if m,
        do: Application.put_env(:ocr_runner, :models, m),
        else: Application.delete_env(:ocr_runner, :models)

      if p,
        do: Application.put_env(:ocr_runner, :pipelines, p),
        else: Application.delete_env(:ocr_runner, :pipelines)
    end)

    :ok
  end

  defp region(order, bbox, label \\ "text", score \\ 0.9),
    do: %{"bbox" => bbox, "label" => label, "score" => score, "order" => order}

  # Small regions (~1% of the page each) so :sparse never fires.
  @two_regions [
    %{"bbox" => [100, 100, 300, 200], "label" => "text", "score" => 0.9, "order" => 0},
    %{"bbox" => [100, 300, 300, 400], "label" => "text", "score" => 0.9, "order" => 1}
  ]

  # replies: model id => text | {text, logprobs} | fun(body) | :error
  #          | {:fail_first, counters, text} (500 on the first call only)
  defp stub_servers(replies, opts \\ []) do
    test_pid = self()
    layout_regions = Keyword.get(opts, :regions, @two_regions)

    HTTPStub.stub(fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/default.jpg") ->
          send(test_pid, {:image, conn.request_path})

          if opts[:image_status],
            do: Plug.Conn.send_resp(conn, opts[:image_status], ""),
            else: Plug.Conn.send_resp(conn, 200, "JPEG:" <> conn.request_path)

        conn.request_path == "/route" ->
          send(test_pid, :routed)

          case opts[:route] do
            %{} = c -> Req.Test.json(conn, c)
            _ -> Plug.Conn.send_resp(conn, 400, "no")
          end

        conn.request_path == "/layout" ->
          if opts[:layout_status] do
            Plug.Conn.send_resp(conn, opts[:layout_status], "")
          else
            Req.Test.json(conn, %{
              "width" => 1000,
              "height" => 2000,
              "model" => "stub-layout",
              "elapsed_ms" => 3,
              "regions" => layout_regions
            })
          end

        conn.request_path == "/v1/chat/completions" ->
          {body, conn} = HTTPStub.json_body(conn)

          prompt =
            body["messages"] |> hd() |> Map.get("content") |> List.last() |> Map.get("text")

          send(test_pid, {:ocr, body["model"], prompt})

          reply =
            case Map.fetch!(replies, body["model"]) do
              {:fail_first, n, text} ->
                :counters.add(n, 1, 1)
                if :counters.get(n, 1) == 1, do: :error, else: text

              r ->
                r
            end

          case reply do
            :error ->
              conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "boom"})

            reply ->
              {text, lps} =
                case reply do
                  f when is_function(f) -> {f.(body), nil}
                  {t, l} -> {t, l}
                  t -> {t, nil}
                end

              choice = %{"message" => %{"content" => text}, "finish_reason" => "stop"}
              choice = if lps, do: Map.put(choice, "logprobs", %{"content" => lps}), else: choice

              Req.Test.json(conn, %{"choices" => [choice], "usage" => %{"completion_tokens" => 5}})
          end
      end
    end)
  end

  defp ocr_calls do
    receive do
      {:ocr, m, p} -> [{m, p} | ocr_calls()]
    after
      0 -> []
    end
  end

  test "regions are scaled to full resolution, cropped, recognized, and joined in order" do
    stub_servers(%{"t-plain" => fn _ -> "Some region text." end})

    assert {:ok, r} = PageProcessor.process(@page, "t-plain")
    assert r.text == "Some region text.\n\nSome region text."
    assert r.layout_model == "stub-layout"
    assert r.layout_ms == 3
    assert r.tiers_used == %{1 => 2}
    assert r.flagged == 0
    assert r.confidence == nil

    assert [%{bbox: bbox, area: area, model: "t-plain", tier: 1, flags: []}, _] = r.regions
    assert Enum.map(bbox, &round/1) == [200, 200, 600, 400]

    assert_in_delta area, 0.01, 1.0e-9
    assert_received {:image, "/iiif/2/page/full/!2000,2000/0/default.jpg"}
    assert_received {:image, "/iiif/2/page/200,200,400,200/full/0/default.jpg"}
    assert_received {:image, "/iiif/2/page/200,600,400,200/full/0/default.jpg"}
  end

  test "default postprocess strips code fences and converts HTML tables" do
    stub_servers(%{"t-plain" => "```markdown\nHello\n```"},
      regions: [region(0, [0, 0, 100, 100])]
    )

    assert {:ok, %{text: "Hello"}} = PageProcessor.process(@page, "t-plain")

    stub_servers(%{"t-plain" => "<table><tr><td>a</td><td>b</td></tr></table>"},
      regions: [region(0, [0, 0, 100, 100])]
    )

    assert {:ok, %{text: "a | b |"}} = PageProcessor.process(@page, "t-plain")
  end

  test ":html postprocess drops <del> and image blocks" do
    html = ~s(<p>Hello <del>struck</del>world</p><div data-label="Image">a cat</div><p>Bye</p>)
    stub_servers(%{"t-html" => html}, regions: [region(0, [0, 0, 100, 100])])
    assert {:ok, %{text: "Hello world\n\nBye"}} = PageProcessor.process(@page, "t-html")
  end

  test ":nemotron postprocess strips coordinate/class tags, picture blocks and escapes" do
    raw =
      "<x_0.1><y_0.2>Title text<x_0.5><y_0.3><class_Title>\n\n" <>
        "<x_0.1><y_0.4>caption of picture<x_0.5><y_0.6><class_Picture>\n\n" <>
        "<x_0.1><y_0.7>a \\* b \\_c\\_<x_0.2><y_0.8><class_Text>"

    stub_servers(%{"t-nemo" => raw}, regions: [region(0, [0, 0, 100, 100])])
    assert {:ok, %{text: "Title text\n\na * b _c_"}} = PageProcessor.process(@page, "t-nemo")
  end

  test ":nemotron keeps a picture block's text only when there's real text in it" do
    poster = String.duplicate("Δ. Μητροπάνος - Β. Παπακωνσταντίνου ", 3)

    raw =
      "<x_0.1><y_0.1>129°<x_0.2><y_0.2><class_Picture>\n\n" <>
        "<x_0.1><y_0.3>#{poster}<x_0.9><y_0.9><class_Picture>\n\n" <>
        "<x_0.1><y_0.95>end<x_0.2><y_0.99><class_Text>"

    assert PageProcessor.nemotron_text(raw) == String.trim_trailing(poster) <> "\n\nend"
  end

  test "nemotron_regions/3 turns Nemotron's blocks into page regions in reading order" do
    raw =
      "<x_0.6543><y_0.2305>Στην Ελλάδα<x_0.8154><y_0.2953><class_Page-header>\n\n" <>
        "<x_0.1><y_0.4>a \\* b<x_0.5><y_0.6><class_Section-header>\n\n" <>
        "<x_0.1><y_0.7>logo<x_0.2><y_0.8><class_Picture>\n\n" <>
        "<x_0.1><y_0.9>no end corner<class_Text>"

    assert [header, heading, picture] = PageProcessor.nemotron_regions(raw, 2000, 1000)

    assert header["label"] == "header" and header["order"] == 0
    assert header["text"] == "Στην Ελλάδα"
    assert Enum.map(header["bbox"], &round/1) == [1309, 231, 1631, 295]

    # Markdown escapes undone, classes mapped to the viewer's labels
    assert {heading["label"], heading["text"]} == {"paragraph_title", "a * b"}
    assert {picture["label"], picture["order"]} == {"picture", 2}

    assert PageProcessor.nemotron_regions(nil, 10, 10) == []
  end

  test "table regions get the table prompt; non-text regions are not recognized" do
    stub_servers(%{"t-plain" => "cell"},
      regions: [region(0, [0, 0, 100, 100], "table"), region(1, [0, 200, 100, 300], "image")]
    )

    assert {:ok, r} = PageProcessor.process(@page, "t-plain")
    assert ocr_calls() == [{"t-plain", "TABLE PROMPT"}]
    assert [%{label: "table", text: "cell"}, %{label: "image", text: nil, tier: nil}] = r.regions
    assert r.text == "cell"
    assert r.tiers_used == %{1 => 1}
  end

  test "overlapping duplicate layout regions are recognized once" do
    stub_servers(%{"t-plain" => "once"},
      regions: [
        region(0, [0, 0, 100, 100], "text", 0.9),
        region(1, [2, 0, 102, 100], "text", 0.5)
      ]
    )

    assert {:ok, %{text: "once", regions: [_]}} = PageProcessor.process(@page, "t-plain")
  end

  test "a flagged tier-1 result escalates to tier 2" do
    stub_servers(%{"t-bad" => String.duplicate("xxk", 60), "t-plain" => "Good text."},
      regions: [region(0, [0, 0, 100, 100])]
    )

    assert {:ok, r} = PageProcessor.process(@page, "t-bad>plain")
    assert r.text == "Good text."
    assert [%{tier: 2, model: "t-plain", flags: [], attempts: [a1, a2]}] = r.regions
    assert %{tier: 1, ok: false, flags: [:repetition]} = a1
    assert %{tier: 2, ok: true} = a2
    refute Map.has_key?(a1, :text)
    assert r.tiers_used == %{2 => 1}
    assert r.flagged == 0
  end

  test "when every tier is flagged, the last non-empty attempt is kept with repetition trimmed" do
    stub_servers(%{"t-bad" => "Start " <> String.duplicate("xxk", 60)},
      regions: [region(0, [0, 0, 100, 100])]
    )

    assert {:ok, r} = PageProcessor.process(@page, "t-bad>bad")
    assert r.text == "Start xxk"
    assert [%{tier: 2, flags: [:repetition]}] = r.regions
    assert r.flagged == 1
  end

  test "low-confidence output escalates and page confidence uses the kept attempt" do
    low = for i <- 1..10, do: %{"token" => "t#{i}", "logprob" => -2.0}

    stub_servers(%{"t-conf" => {"Unsure text.", low}, "t-plain" => "Sure text."},
      regions: [region(0, [0, 0, 100, 100])]
    )

    assert {:ok, r} = PageProcessor.process(@page, "t-conf>plain")
    assert r.text == "Sure text."

    assert [%{tier: 2, attempts: [%{flags: [:low_confidence], confidence: %{n: 10}}, _]}] =
             r.regions

    # kept attempt (tier 2) has no logprobs
    assert r.confidence == nil

    hi = for i <- 1..10, do: %{"token" => "t#{i}", "logprob" => -0.01}
    stub_servers(%{"t-conf" => {"Sure text.", hi}}, regions: [region(0, [0, 0, 100, 100])])

    assert {:ok, %{confidence: %{n: 10, low_rate: +0.0}, tiers_used: %{1 => 1}}} =
             PageProcessor.process(@page, "t-conf>plain")
  end

  test "recognizer errors become :error attempts; other regions still count" do
    calls = :counters.new(1, [])

    stub_servers(%{"t-plain" => {:fail_first, calls, "Ok."}},
      regions: [region(0, [0, 0, 100, 100]), region(1, [0, 200, 100, 300])]
    )

    capture_log(fn ->
      assert {:ok, r} = PageProcessor.process(@page, "t-plain", concurrency: 1)
      assert r.text == "Ok."
      assert [%{flags: [:error], text: ""}, %{text: "Ok."}] = r.regions
    end)
  end

  test "a page where every model call failed is an error, not an empty page" do
    stub_servers(%{"t-plain" => :error}, regions: [region(0, [0, 0, 100, 100])])

    capture_log(fn ->
      assert {:error, {:model_failed, "t-plain", err}} = PageProcessor.process(@page, "t-plain")
      assert err =~ "500"
    end)
  end

  test "a failing page-mode model with no fallback is an error (e.g. a crashing Nemotron)" do
    stub_servers(%{"t-page" => :error})

    capture_log(fn ->
      assert {:error, {:model_failed, "t-page", _}} = PageProcessor.process(@page, "t-page")
    end)
  end

  test "a failing page-mode model falls back to later tiers when there are some" do
    stub_servers(%{"t-page" => :error, "t-plain" => "Region."})

    capture_log(fn ->
      assert {:ok, r} = PageProcessor.process(@page, "t-page>plain")
      assert r.text == "Region.\n\nRegion."
    end)
  end

  test "page-mode first tier: whole-page text, layout regions kept for segmentation" do
    # page-mode output is assessed as a text region covering the whole page,
    # so it must be >= 1200 chars to avoid :sparse
    page_text = Enum.map_join(1..300, " ", &"w#{&1}")
    stub_servers(%{"t-page" => page_text})

    assert {:ok, r} = PageProcessor.process(@page, "t-page>plain")
    assert r.text == page_text
    assert [%{label: "page", order: -1, tier: 1, bbox: [0, 0, 2000, 4000]} | rest] = r.regions
    assert length(rest) == 2
    assert Enum.all?(rest, &(&1.text == nil and &1.model == "t-page"))
    assert ocr_calls() == [{"t-page", "OCR"}]
    assert_received {:image, "/iiif/2/page/0,0,2000,4000/!1600,1600/0/default.jpg"}
  end

  test "flagged page-mode output falls back to region recognition with later tiers" do
    stub_servers(%{"t-page" => String.duplicate("xxk", 60), "t-plain" => "Region."})

    assert {:ok, r} = PageProcessor.process(@page, "t-page>plain")
    assert r.text == "Region.\n\nRegion."
    assert Enum.all?(r.regions, &(&1.model == "t-plain" and &1.tier == 1))
  end

  test "short page-mode output (e.g. a title page) is not flagged :sparse and stays on tier 1" do
    stub_servers(%{"t-page" => "Title page.", "t-plain" => "should not be called"})
    assert {:ok, r} = PageProcessor.process(@page, "t-page>plain")
    assert r.text == "Title page."
    assert Enum.all?(r.regions, &(&1.model == "t-page"))
    assert r.flagged == 0
  end

  test "model_for picks the engine model from expected scripts" do
    # single tier: flags (e.g. :sparse) don't matter, output is kept
    stub_servers(%{"lat" => "Latin.", "jpn" => "日本", "def" => "Default."})

    assert {:ok, %{text: "日本"}} =
             PageProcessor.process(Map.put(@page, :expected_scripts, [:han, :kana]), "t-script")

    assert {:ok, %{text: "Latin."}} =
             PageProcessor.process(Map.put(@page, :expected_scripts, [:latin]), "t-script")

    assert {:ok, %{text: "Default."}} =
             PageProcessor.process(Map.put(@page, :expected_scripts, [:greek]), "t-script")

    assert {:ok, %{text: "Default."}} = PageProcessor.process(@page, "t-script")
  end

  test "layout: false recognizes the whole page as one region without calling layout" do
    stub_servers(%{"t-plain" => Enum.map_join(1..300, " ", &"w#{&1}")}, layout_status: 599)

    assert {:ok, r} = PageProcessor.process(@page, "t-plain", layout: false)
    assert r.layout_model == "none"
    assert [%{bbox: bbox, area: 1.0, flags: []}] = r.regions
    assert Enum.map(bbox, &round/1) == [0, 0, 2000, 4000]
  end

  test "layout failure falls back to the whole page" do
    stub_servers(%{"t-plain" => "x"}, layout_status: 404)

    log =
      capture_log(fn ->
        assert {:ok, %{layout_model: "none", regions: [_]}} =
                 PageProcessor.process(@page, "t-plain")
      end)

    assert log =~ "layout failed"
  end

  test "layout with no regions falls back to the whole page" do
    stub_servers(%{"t-plain" => "x"}, regions: [])

    assert {:ok, %{layout_model: "stub-layout", regions: [%{area: 1.0}]}} =
             PageProcessor.process(@page, "t-plain")
  end

  test "working image fetch failure is an error" do
    stub_servers(%{}, image_status: 404)
    assert {:error, {:http, 404, _}} = PageProcessor.process(@page, "t-plain")
  end

  test "unknown pipeline raises" do
    assert_raise ArgumentError, fn -> PageProcessor.process(@page, "nope") end
  end

  test ":dots_layout and :lighton postprocessors" do
    dots = ~s([{"bbox": [0, 0, 1, 1], "category": "Text", "text": "## Dots"}])
    stub_servers(%{"t-dots" => dots}, regions: [region(0, [0, 0, 100, 100])])
    assert {:ok, %{text: "Dots"}} = PageProcessor.process(@page, "t-dots")

    lighton = ~s(<p>Text</p><div data-label="Image">a cat</div>)
    stub_servers(%{"t-lighton" => lighton}, regions: [region(0, [0, 0, 100, 100])])
    assert {:ok, %{text: "Text"}} = PageProcessor.process(@page, "t-lighton")
  end

  test "\"none\" segments the page without recognizing it" do
    stub_servers(%{})

    assert {:ok, r} = PageProcessor.process(@page, "none")
    assert r.text == "" and r.tiers_used == %{} and r.flagged == 0
    assert r.layout_model == "stub-layout"
    assert [%{bbox: bbox, text: nil, model: nil, tier: nil}, _] = r.regions
    assert Enum.map(bbox, &round/1) == [200, 200, 600, 400]
    assert ocr_calls() == []
  end

  test "process_route/3 rotates a sideways page upright and reads it whole" do
    stub_servers(%{"t-plain" => "Upright."}, layout_status: 599)

    assert {:ok, r} =
             PageProcessor.process_route(@page, %{"pipeline" => "t-plain", "rotate" => 90})

    assert r.text == "Upright." and r.layout_model == "none"
    assert r.route == %{"pipeline" => "t-plain", "rotate" => 90}
    assert_received {:image, "/iiif/2/page/0,0,2000,4000/!1600,1600/270/default.jpg"}

    # an unknown rotation counts as upright
    assert {:ok, %{route: %{rotate: 45}}} =
             PageProcessor.process_route(@page, %{pipeline: "t-plain", rotate: 45}, layout: false)
  end

  describe "auto (routed)" do
    setup do
      prev = Application.get_env(:ocr_runner, :router_backend)
      Application.put_env(:ocr_runner, :router_backend, :http)

      on_exit(fn ->
        if prev,
          do: Application.put_env(:ocr_runner, :router_backend, prev),
          else: Application.delete_env(:ocr_runner, :router_backend)
      end)
    end

    @printed %{
      "scripts" => ["latin"],
      "material" => "printed",
      "layout" => "simple",
      "has_text" => true,
      "rotate" => 0
    }

    test "routes the page, then runs the chosen pipeline" do
      stub_servers(%{"t-plain" => "Routed."}, route: @printed)

      for name <- ["auto", "auto-accurate"] do
        assert {:ok, r} = PageProcessor.process(@page, name)
        assert_received :routed
        assert r.route.pipeline in ["nemotron-page", "chandra-page"]
      end
    end

    test "falls back to lighton4b when routing fails" do
      stub_servers(%{"t-html" => "<p>Fallback.</p>"})

      log =
        capture_log(fn ->
          assert {:ok, %{text: "Fallback.\n\nFallback."}} = PageProcessor.process(@page, "auto")
        end)

      assert log =~ "router failed"
    end
  end
end
