defmodule GlamScribe.RawClassification do
  @moduledoc """
  The one place a page's routing classification is made from model outputs.

  Whoever runs the models (a volunteer's browser, or the command-line worker
  via `PageRouter.raw_page/1`) sends what the models produced, and this module turns it into the classification
  `PageRouter.decide/4` routes on:

      %{"v" => 1,
        "page" => %{"scripts" => [14], "material" => [7], "layout" => [5],
                    "has_text" => [1], "rotated_text" => [1], "orientation" => [4]},
        "script" => %{"script" => [[14], ...], "orientation" => [[4], ...]},   # optional
        "layout" => %{"width" => w, "height" => h,
                      "regions" => [%{"bbox" => [x1, y1, x2, y2], "label" => l, "score" => s}]}}  # optional

  - `"page"`: the page classifier's head probabilities (`router/model/labels.json`),
    decoded by `RouterModel.decode/2`.
  - `"script"`: the crop script model's per-window probabilities
    (`router/model/script_labels.json`), voted by `ScriptModel.aggregate/3`;
    its scripts and rotation win (`PageRouter.merge_script/2`).
  - `"layout"`: PP-DocLayoutV3 regions after post-processing (that stays with
    the model, since browsers read regions too), called table or TOC by
    `GlamScribe.TableKind` (`PageRouter.merge_layout/2`).

  Volunteer input is untrusted: shapes must match the model specs, every
  probability must be a number in [0, 1], and sizes are capped.
  """

  alias GlamScribe.{LayoutModel, PageRouter, RouterModel, ScriptModel}

  @max_windows 160
  @max_regions 300
  @max_side 20_000

  @doc "Validate and decide. `{:ok, classification}` or `{:error, :invalid_classification}`."
  def classify(raw) when is_map(raw) do
    with :ok <- validate(raw) do
      raw = raw |> floats() |> Map.update!("page", &clamp_page/1)
      c = RouterModel.decode(raw["page"], RouterModel.spec())
      {:ok, refine(c, raw)}
    end
  end

  def classify(_), do: {:error, :invalid_classification}

  # the script and layout parts of a (validated) raw map, applied to the
  # decoded page classification
  defp refine(c, raw) do
    c
    |> then(fn c ->
      case raw["script"] do
        %{"script" => sp, "orientation" => op} ->
          PageRouter.merge_script(c, ScriptModel.aggregate(sp, op, ScriptModel.spec()))

        _ ->
          c
      end
    end)
    |> then(fn c ->
      case raw["layout"] do
        %{} = l -> PageRouter.merge_layout(c, l)
        _ -> c
      end
    end)
  end

  @doc "`:ok` or `{:error, :invalid_classification}`."
  def validate(raw) do
    checks = [
      fn -> page_ok?(raw["page"]) end,
      fn -> is_nil(raw["script"]) or script_ok?(raw["script"]) end,
      fn -> is_nil(raw["layout"]) or layout_ok?(raw["layout"]) end
    ]

    if Enum.all?(checks, & &1.()), do: :ok, else: {:error, :invalid_classification}
  rescue
    # a spec file missing on this node, or a wildly malformed payload
    _ -> {:error, :invalid_classification}
  end

  defp page_ok?(%{} = page) do
    Enum.all?(RouterModel.spec()["outputs"], fn o ->
      n = if o["type"] == "binary", do: 1, else: length(o["classes"])
      probs?(page[o["name"]], n)
    end)
  end

  defp page_ok?(_), do: false

  defp script_ok?(%{"script" => sp, "orientation" => op}) when is_list(sp) and is_list(op) do
    spec = ScriptModel.spec()
    n = length(sp)
    nc = length(spec["outputs"]["script"])
    no = length(spec["outputs"]["orientation"])

    n in 1..@max_windows and length(op) == n and Enum.all?(sp, &probs?(&1, nc)) and
      Enum.all?(op, &probs?(&1, no))
  end

  defp script_ok?(_), do: false

  defp layout_ok?(%{"width" => w, "height" => h, "regions" => rs})
       when is_number(w) and is_number(h) and is_list(rs) do
    labels = layout_labels()

    w >= 1 and w <= @max_side and h >= 1 and h <= @max_side and length(rs) <= @max_regions and
      Enum.all?(rs, fn
        %{"bbox" => [_, _, _, _] = b, "label" => l, "score" => s} ->
          Enum.all?(b, &(is_number(&1) and &1 >= -1 and &1 <= max(w, h) + 1)) and l in labels and
            prob?(s)

        _ ->
          false
      end)
  end

  defp layout_ok?(_), do: false

  defp layout_labels,
    do: LayoutModel.raw_labels() |> Enum.map(&LayoutModel.label_for/1) |> Enum.uniq()

  defp probs?(l, n) when is_list(l), do: length(l) == n and Enum.all?(l, &prob?/1)
  defp probs?(_, _), do: false

  # quantized models' sigmoids land a hair outside [0, 1] (the uint8 page
  # classifier gave a Chinese table page a script score of -5.96e-8), which
  # is rounding, not a bad payload
  @eps 1.0e-4
  defp prob?(x), do: is_number(x) and x >= -@eps and x <= 1 + @eps

  # the spec's outputs, which validate/1 has checked are lists of numbers
  # JSON from a browser has no float type: JSON.stringify(1.0) is "1", so a
  # saturated probability (Firefox's WebGPU gives exact 1s and 0s) arrives as
  # an integer, which Float.round/2 and friends refuse. Probabilities and
  # scores become floats; bboxes and sizes stay as sent.
  defp floats(raw) do
    raw
    |> Map.update!("page", fn page -> Map.new(page, fn {k, v} -> {k, float_list(v)} end) end)
    |> update_present("script", fn s -> Map.new(s, fn {k, v} -> {k, float_list(v)} end) end)
    |> update_present("layout", fn l ->
      Map.update(l, "regions", [], fn rs ->
        Enum.map(rs, &Map.update!(&1, "score", fn s -> s / 1 end))
      end)
    end)
  end

  defp update_present(map, key, fun),
    do: if(is_map(map[key]), do: Map.update!(map, key, fun), else: map)

  defp float_list(l) when is_list(l), do: Enum.map(l, &float_list/1)
  defp float_list(x) when is_number(x), do: x / 1

  defp clamp_page(page) do
    for o <- RouterModel.spec()["outputs"], reduce: page do
      acc -> Map.update!(acc, o["name"], fn l -> Enum.map(l, &(&1 |> max(0.0) |> min(1.0))) end)
    end
  end

  @doc false
  # for tests and callers holding a layout result with atom keys
  def layout_map(%{width: w, height: h, regions: rs}),
    do: %{
      "width" => w,
      "height" => h,
      "regions" => Enum.map(rs, &%{"bbox" => &1.bbox, "label" => &1.label, "score" => &1.score})
    }
end
