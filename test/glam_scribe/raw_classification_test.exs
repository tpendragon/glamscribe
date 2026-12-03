defmodule GlamScribe.RawClassificationTest do
  use ExUnit.Case, async: true
  alias GlamScribe.{LayoutModel, PageRouter, RawClassification, RouterModel, ScriptModel}

  @nscripts 14

  # one-hot-ish probabilities over the spec's classes
  defp onehot(classes, pick, p \\ 0.9) do
    n = length(classes)
    rest = (1 - p) / max(n - 1, 1)
    Enum.map(classes, &if(to_string(&1) == to_string(pick), do: p, else: rest))
  end

  defp page(scripts \\ "latin", material \\ "printed", layout \\ "simple") do
    outs = Map.new(RouterModel.spec()["outputs"], &{&1["name"], &1})

    %{
      "scripts" => Enum.map(outs["scripts"]["classes"], &if(&1 == scripts, do: 0.9, else: 0.01)),
      "material" => onehot(outs["material"]["classes"], material),
      "layout" => onehot(outs["layout"]["classes"], layout),
      "has_text" => [0.98],
      "rotated_text" => [0.02],
      "orientation" => onehot(outs["orientation"]["classes"], 0)
    }
  end

  defp windows(script, n, orient \\ [0.97, 0.01, 0.01, 0.01]) do
    classes = ScriptModel.spec()["outputs"]["script"]

    %{
      "script" => List.duplicate(onehot(classes, script), n),
      "orientation" => List.duplicate(orient, n)
    }
  end

  test "decodes the page classifier's heads like RouterModel.decode/2" do
    assert {:ok, c} = RawClassification.classify(%{"page" => page("cyrillic")})
    assert c["scripts"] == ["cyrillic"] and c["material"] == "printed" and c["has_text"]
    refute Map.has_key?(c, "table_kind")
  end

  test "the script model's vote and the layout's table/TOC call are applied" do
    raw = %{
      "page" => page("latin"),
      "script" => windows("hebrew", 12, [0.02, 0.02, 0.94, 0.02]),
      "layout" => %{
        "width" => 1000,
        "height" => 1400,
        "regions" => [%{"bbox" => [50, 100, 950, 1300], "label" => "toc", "score" => 0.97}]
      }
    }

    assert {:ok, c} = RawClassification.classify(raw)

    assert c["scripts"] == ["hebrew"] and c["rotate"] == 180 and
             c["rotate_source"] == "script_model"

    assert c["table_kind"] == "toc"
    # and it routes like any classification
    assert PageRouter.decide(c, [:hebrew], :volunteer).rotate == 180
  end

  test "untrusted input: wrong shapes, out-of-range values and oversize payloads are rejected" do
    bad = [
      nil,
      %{},
      %{"page" => Map.delete(page(), "material")},
      %{"page" => %{page() | "scripts" => List.duplicate(0.1, @nscripts - 1)}},
      %{"page" => %{page() | "has_text" => [1.5]}},
      %{"page" => %{page() | "layout" => ["x", 0, 0, 0, 0]}},
      %{"page" => page(), "script" => %{"script" => [[0.5]], "orientation" => [[1, 0, 0, 0]]}},
      %{"page" => page(), "script" => windows("latin", 200)},
      %{"page" => page(), "script" => %{windows("latin", 3) | "orientation" => [[1, 0, 0, 0]]}},
      %{"page" => page(), "layout" => %{"width" => 0, "height" => 10, "regions" => []}},
      %{"page" => page(), "script" => "latin"},
      %{"page" => page(), "layout" => "simple"},
      %{"page" => page(), "layout" => %{"width" => 10, "height" => 10, "regions" => ["x"]}},
      # not decoded JSON at all
      ~D[2026-01-01],
      %{
        "page" => page(),
        "layout" => %{
          "width" => 100,
          "height" => 100,
          "regions" => [%{"bbox" => [0, 0, 50, 50], "label" => "evil", "score" => 0.9}]
        }
      },
      %{
        "page" => page(),
        "layout" => %{
          "width" => 100,
          "height" => 100,
          "regions" =>
            List.duplicate(%{"bbox" => [0, 0, 5, 5], "label" => "text", "score" => 0.9}, 301)
        }
      }
    ]

    for raw <- bad do
      assert RawClassification.classify(raw) == {:error, :invalid_classification}, inspect(raw)
    end
  end

  test "a quantized model's rounding just outside [0, 1] is accepted (and clamped)" do
    # the uint8 page classifier gave a real Chinese table page -5.96e-8
    scripts = page()["scripts"] |> List.replace_at(3, -5.960464477539063e-8)
    raw = %{"page" => %{page() | "scripts" => scripts}}
    assert {:ok, c} = RawClassification.classify(raw)

    assert c["scripts"] ==
             RawClassification.classify(%{"page" => page()}) |> elem(1) |> Map.get("scripts")

    # a real out-of-range value is still refused
    bad = %{"page" => %{page() | "scripts" => List.replace_at(page()["scripts"], 3, -0.2)}}
    assert RawClassification.classify(bad) == {:error, :invalid_classification}
  end

  test "saturated probabilities sent as JSON integers (1, 0) decode like floats" do
    # JavaScript's JSON.stringify(1.0) is "1": a confident head arrives as an
    # integer, which Float.round/2 refused (500s on submit)
    outs = Map.new(RouterModel.spec()["outputs"], &{&1["name"], &1})
    exact = fn classes, pick -> Enum.map(classes, &if(to_string(&1) == pick, do: 1, else: 0)) end

    page = %{
      page()
      | "material" => exact.(outs["material"]["classes"], "printed"),
        "layout" => exact.(outs["layout"]["classes"], "simple"),
        "orientation" => exact.(outs["orientation"]["classes"], "0"),
        "has_text" => [1],
        "rotated_text" => [0]
    }

    script = ScriptModel.spec()["outputs"]["script"]

    raw = %{
      "page" => page,
      "script" => %{
        "script" => List.duplicate(exact.(script, "latin"), 3),
        "orientation" => List.duplicate([1, 0, 0, 0], 3)
      },
      "layout" => %{
        "width" => 1000,
        "height" => 1400,
        "regions" => [%{"bbox" => [50, 100, 950, 1300], "label" => "table", "score" => 1}]
      }
    }

    assert {:ok, c} = RawClassification.classify(raw)
    assert c["material_p"] === 1.0 and c["orientation_p"] === 1.0
    assert c["material"] == "printed" and c["has_text"]
    assert c["table_kind"] == "table"
  end

  @tag :eval_images
  @tag timeout: 120_000
  test "the coordinator's own models decide the same way through raw outputs" do
    if ScriptModel.available?() and LayoutModel.available?() do
      img = File.read!(Path.expand("../../evals/images/zh_toc__e762a83c_001.jpg", __DIR__))
      {:ok, heads} = RouterModel.raw(img)
      {:ok, s} = ScriptModel.raw(img)
      {:ok, l} = LayoutModel.detect(img)

      raw = %{
        "page" => Map.delete(heads, "elapsed_ms"),
        "script" => Map.delete(s, "elapsed_ms"),
        "layout" => RawClassification.layout_map(l)
      }

      assert {:ok, c} = RawClassification.classify(raw)

      assert "han" in c["scripts"] and c["rotate_source"] == "script_model"
      assert c["table_kind"] == "toc"
      assert PageRouter.decide(c, [:han], :volunteer, "Chinese").pipeline == "browser-chandra2"
    end
  end
end
