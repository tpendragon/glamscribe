defmodule OcrRunner.LayoutModel do
  @moduledoc """
  PP-DocLayoutV3 layout detection run in-process with ONNX Runtime via Ortex:
  no Python service needed.

  The ONNX graph (`model_server/scripts/export_layout_onnx.py`) takes the
  decoded page as raw uint8 RGB pixels and does the resize/normalisation
  itself, so all this module does with pixels is decode the JPEG. The graph
  returns per-query class scores, normalised boxes and reading-order votes;
  `postprocess/5`, `dedupe/3` and `xycut_order/2` are ports of
  `model_server/layout.py` (HF `post_process_object_detection`, then dedupe,
  then optional XY-cut ordering).

  `detect/2` returns the same map as `OcrRunner.Layout.detect/2` does for the
  HTTP service.
  """

  @model_name "PP-DocLayoutV3"
  @default_threshold 0.3
  @max_detections 300

  # PaddleX label_list, index-aligned with the model's 25 class scores.
  @raw_labels ~w(abstract algorithm aside_text chart content display_formula
                 doc_title figure_title footer footer_image footnote
                 formula_number header header_image image inline_formula
                 number paragraph_title reference reference_content seal
                 table text vertical_text vision_footnote)

  # Normalised, pipeline-facing label set (same as layout.py LABEL_MAP).
  @label_map %{
    "abstract" => "text",
    "content" => "toc",
    "display_formula" => "formula",
    "inline_formula" => "formula",
    "doc_title" => "title",
    "paragraph_title" => "heading",
    "figure_title" => "caption",
    "footer_image" => "footer",
    "header_image" => "header",
    "vision_footnote" => "footnote",
    "number" => "page_number",
    "reference_content" => "reference"
  }

  @head_labels ~w(header)
  @tail_labels ~w(aside_text footnote footer page_number)

  def path,
    do:
      Application.get_env(
        :ocr_runner,
        :layout_onnx,
        OcrRunner.Paths.path("model_server/models/pp_doclayout_v3.onnx")
      )

  @doc "Is the exported ONNX file present?"
  def available?, do: File.regular?(path())

  def raw_labels, do: @raw_labels

  def label_for(raw_label), do: Map.get(@label_map, raw_label, raw_label)

  @doc """
  Detect regions on a page image (jpeg/png binary).

  Options: `order: "model" | "xycut"` (default model), `direction:
  "ltr" | "rtl" | "vertical_rtl" | "auto"` (xycut only; default auto),
  `threshold:` (default #{@default_threshold}).

  Returns `{:ok, %{width, height, model, elapsed_ms, regions: [%{bbox, label,
  score, order}]}}` with regions in reading order.
  """
  def detect(image, opts \\ []) when is_binary(image) do
    with {:ok, img} <- StbImage.read_binary(image) do
      %StbImage{shape: {h, w, 3}, data: data} = to_rgb(img)
      model = load()
      t0 = System.monotonic_time(:microsecond)
      input = data |> Nx.from_binary(:u8) |> Nx.reshape({1, h, w, 3})

      {scores, boxes, votes} =
        model
        |> Ortex.run(input)
        |> Tuple.to_list()
        |> Enum.map(&Nx.backend_transfer/1)
        |> List.to_tuple()

      threshold = Keyword.get(opts, :threshold, @default_threshold)
      regions = scores |> postprocess(boxes, votes, {w, h}, threshold) |> dedupe(w, h)
      ms = (System.monotonic_time(:microsecond) - t0) / 1000

      regions =
        case to_string(Keyword.get(opts, :order, "model")) do
          "xycut" -> xycut_order(regions, to_string(Keyword.get(opts, :direction, "auto")))
          _ -> regions
        end

      {:ok,
       %{
         width: w,
         height: h,
         model: @model_name,
         elapsed_ms: Float.round(ms, 1),
         regions:
           Enum.with_index(regions, fn r, i ->
             %{
               bbox: Enum.map(r.bbox, &round_half_even/1),
               label: r.label,
               score: Float.round(r.score, 4),
               order: i
             }
           end)
       }}
    end
  rescue
    e -> {:error, {:layout_model, Exception.message(e)}}
  end

  @doc """
  Turn raw graph outputs into regions in the model's reading order, like the
  HF processor's `post_process_object_detection` plus layout.py's clipping:

    * every (query, class) pair scoring >= threshold, best #{@max_detections}
    * ordered by the query's rank in ascending `order_votes`
    * boxes scaled to the page, clipped, and dropped if under 2 px

  `scores` is `{1, 300, 25}`, `boxes` `{1, 300, 4}` (normalised x1 y1 x2 y2),
  `votes` `{1, 300}`. Returns `[%{bbox, raw_label, label, score}]` with float
  bboxes (rounding happens at the very end, as in the service).
  """
  def postprocess(scores, boxes, votes, {w, h}, threshold \\ @default_threshold) do
    # scale in f32 like torch does, so boxes match to the last bit
    boxes =
      boxes
      |> Nx.reshape({:auto, 4})
      |> Nx.multiply(Nx.tensor([w, h, w, h], type: :f32))
      |> Nx.to_list()
      |> List.to_tuple()

    rank =
      votes
      |> Nx.to_flat_list()
      |> Enum.with_index()
      |> Enum.sort_by(fn {v, _query} -> v end)
      |> Enum.with_index(fn {_v, query}, r -> {query, r} end)
      |> Map.new()

    labels = List.to_tuple(@raw_labels)

    for {row, query} <-
          scores |> Nx.reshape({:auto, tuple_size(labels)}) |> Nx.to_list() |> Enum.with_index(),
        {score, class} <- Enum.with_index(row),
        score >= threshold do
      {score, query, class}
    end
    |> Enum.sort_by(fn {score, _, _} -> score end, :desc)
    |> Enum.take(@max_detections)
    |> Enum.sort_by(fn {_, query, _} -> rank[query] end)
    |> Enum.flat_map(fn {score, query, class} ->
      [x1, y1, x2, y2] = elem(boxes, query)
      {x1, x2} = {clamp(x1, w), clamp(x2, w)}
      {y1, y2} = {clamp(y1, h), clamp(y2, h)}

      if x2 - x1 < 2 or y2 - y1 < 2 do
        []
      else
        raw = elem(labels, class)
        [%{bbox: [x1, y1, x2, y2], raw_label: raw, label: label_for(raw), score: score}]
      end
    end)
  end

  defp clamp(v, max), do: max(0.0, min(v * 1.0, max * 1.0))

  @doc """
  Greedy NMS tuned for DETR layout output, keeping the input (reading) order
  among survivors. Highest score first, a region is dropped if it

    * overlaps a kept region with IoU > `iou_thr` (any label: the top-k over
      query x class can emit one query twice with different labels),
    * or has the same raw label and mostly contains / is contained in a kept
      region (intersection over the smaller area > `contain_thr`).

  Before that, low-confidence (< `page_conf`) regions covering > 80% of the
  page are dropped (typical false table/image on blank pages).
  """
  def dedupe(regions, width, height, opts \\ []) do
    iou_thr = Keyword.get(opts, :iou_thr, 0.7)
    contain_thr = Keyword.get(opts, :contain_thr, 0.8)
    page_conf = Keyword.get(opts, :page_conf, 0.5)
    page = width * height * 1.0

    regions
    |> Enum.with_index()
    |> Enum.reject(fn {r, _} -> r.score < page_conf and area(r.bbox) > 0.8 * page end)
    |> Enum.sort_by(fn {r, _} -> r.score end, :desc)
    |> Enum.reduce([], fn {r, _} = cand, kept ->
      keep? =
        Enum.all?(kept, fn {k, _} ->
          iou(r.bbox, k.bbox) <= iou_thr and
            not (r.raw_label == k.raw_label and io_min(r.bbox, k.bbox) > contain_thr)
        end)

      if keep?, do: [cand | kept], else: kept
    end)
    |> Enum.sort_by(fn {_, i} -> i end)
    |> Enum.map(fn {r, _} -> r end)
  end

  def iou(a, b) do
    inter = intersection(a, b)
    if inter <= 0, do: 0.0, else: inter / (area(a) + area(b) - inter)
  end

  # intersection over the smaller box's area (1.0 = one box inside the other)
  defp io_min(a, b) do
    smaller = min(area(a), area(b))
    if smaller > 0, do: intersection(a, b) / smaller, else: 0.0
  end

  defp intersection([ax1, ay1, ax2, ay2], [bx1, by1, bx2, by2]) do
    max(0.0, min(ax2, bx2) - max(ax1, bx1)) * max(0.0, min(ay2, by2) - max(ay1, by1))
  end

  defp area([x1, y1, x2, y2]), do: (x2 - x1) * (y2 - y1)

  @doc """
  `"auto"` direction: vertical_rtl if vertical text dominates the text area,
  else ltr (RTL scripts can't be told apart by geometry; pass "rtl").
  """
  def guess_direction(regions) do
    vert = regions |> Enum.filter(&(&1.raw_label == "vertical_text")) |> sum_area()
    horiz = regions |> Enum.filter(&(&1.label in ~w(text heading title))) |> sum_area()
    if vert > horiz, do: "vertical_rtl", else: "ltr"
  end

  defp sum_area(regions), do: regions |> Enum.map(&area(&1.bbox)) |> Enum.sum()

  @doc """
  Recursive XY-cut reading order (port of layout.py `xycut_order`).

  At each node, find whitespace gaps in the y and x projections and cut along
  the axis with the widest gap (ties: y first, x first for vertical scripts).
  Bands are read top to bottom; columns left to right for ltr, right to left
  for rtl / vertical_rtl. Headers go first and marginalia, footnotes, footers
  and page numbers last, as PaddleX does.
  """
  def xycut_order(regions, direction \\ "ltr")
  def xycut_order(regions, "auto"), do: xycut_order(regions, guess_direction(regions))

  def xycut_order(regions, direction) when direction in ~w(ltr rtl vertical_rtl) do
    cfg = %{x_rev: direction in ~w(rtl vertical_rtl), prefer_x: direction == "vertical_rtl"}
    # shrink boxes slightly so marginal overlaps don't block a cut
    items = Enum.map(regions, &{shrink(&1.bbox), &1})

    head = Enum.filter(items, fn {_, r} -> r.label in @head_labels end)
    body = Enum.reject(items, fn {_, r} -> r.label in @head_labels or r.label in @tail_labels end)
    tail = for lab <- @tail_labels, do: Enum.filter(items, fn {_, r} -> r.label == lab end)

    [head, body | tail]
    |> Enum.flat_map(&xycut(&1, cfg, 0))
    |> Enum.map(fn {_, r} -> r end)
  end

  def xycut_order(_regions, direction),
    do: raise(ArgumentError, "unknown direction #{inspect(direction)}")

  defp shrink([x1, y1, x2, y2]) do
    {dx, dy} = {(x2 - x1) * 0.04, (y2 - y1) * 0.04}
    [x1 + dx, y1 + dy, x2 - dx, y2 - dy]
  end

  defp xycut(items, _cfg, depth) when length(items) <= 1 or depth > 64, do: items

  defp xycut(items, cfg, depth) do
    ys = gaps(Enum.map(items, fn {[_, y1, _, y2], _} -> {y1, y2} end))
    xs = gaps(Enum.map(items, fn {[x1, _, x2, _], _} -> {x1, x2} end))

    if ys == [] and xs == [] do
      fallback(items, cfg)
    else
      best_y = ys |> Enum.map(fn {s, e} -> e - s end) |> Enum.max(fn -> -1 end)
      best_x = xs |> Enum.map(fn {s, e} -> e - s end) |> Enum.max(fn -> -1 end)

      {axis, cuts} =
        if best_x > best_y or (best_x == best_y and cfg.prefer_x),
          do: {0, xs},
          else: {1, ys}

      cuts = Enum.map(cuts, fn {s, e} -> (s + e) / 2 end)

      groups =
        Enum.group_by(items, fn {b, _} ->
          c = (Enum.at(b, axis) + Enum.at(b, axis + 2)) / 2
          Enum.count(cuts, &(c > &1))
        end)

      keys = 0..length(cuts)
      keys = if axis == 0 and cfg.x_rev, do: Enum.reverse(keys), else: keys
      Enum.flat_map(keys, &xycut(Map.get(groups, &1, []), cfg, depth + 1))
    end
  end

  # empty gaps (>= 1px) in the union of 1-D intervals
  defp gaps(intervals) do
    [{_, first_end} | rest] = Enum.sort(intervals)

    {gaps, _} =
      Enum.reduce(rest, {[], first_end}, fn {s, e}, {acc, cur_end} ->
        acc = if s - cur_end >= 1.0, do: [{cur_end, s} | acc], else: acc
        {acc, max(cur_end, e)}
      end)

    Enum.reverse(gaps)
  end

  # no clean cut: group into lines (or columns for vertical text), then sort
  defp fallback(items, %{prefer_x: true}) do
    Enum.sort_by(items, fn {[x1, y1, x2, _], _} -> {-(x1 + x2) / 2, y1} end)
  end

  defp fallback(items, %{x_rev: x_rev}) do
    med_h = items |> Enum.map(fn {[_, y1, _, y2], _} -> y2 - y1 end) |> median()
    med_h = if med_h == 0, do: 1.0, else: med_h

    Enum.sort_by(items, fn {[x1, y1, x2, _], _} ->
      {round_half_even(y1 / (med_h * 0.5)), if(x_rev, do: -x2, else: x1)}
    end)
  end

  defp median(xs) do
    sorted = Enum.sort(xs)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
  end

  @doc "Python's `round/1`: to nearest integer, ties to even."
  def round_half_even(x) when is_integer(x), do: x

  def round_half_even(x) do
    f = Float.floor(x)

    cond do
      x - f > 0.5 -> trunc(f) + 1
      x - f < 0.5 -> trunc(f)
      rem(trunc(f), 2) == 0 -> trunc(f)
      true -> trunc(f) + 1
    end
  end

  defp to_rgb(%StbImage{shape: {_, _, 3}} = img), do: img

  defp to_rgb(%StbImage{shape: {h, w, c}, data: data}) do
    rgb =
      for <<pixel::binary-size(c) <- data>>, into: <<>> do
        case {c, pixel} do
          {1, <<g>>} -> <<g, g, g>>
          {2, <<g, _a>>} -> <<g, g, g>>
          {4, <<r, g, b, _a>>} -> <<r, g, b>>
        end
      end

    StbImage.new(rgb, {h, w, 3})
  end

  # Load once per node; Ortex models are safe to share across processes.
  defp load do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        model = Ortex.load(path())
        :persistent_term.put(__MODULE__, model)
        model

      model ->
        model
    end
  end
end
