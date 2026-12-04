defmodule GlamScribe.ModelBlocks do
  @moduledoc """
  The blocks a model reports with its own text when it reads a whole page:
  a box and a label per block, so the text can be placed on the page (IIIF
  annotations, the viewer) instead of only on the whole canvas.

  Chandra answers in HTML, one `<div data-bbox="x1 y1 x2 y2"
  data-label="Text">` per block, its box 0-1000 on each axis of the image
  it read. Workers turn a page upright before reading it (clockwise by
  `360 - rotate`, the route's `rotate`), so a box is scaled to the page
  turned upright and then turned back to the page's own pixels (the IIIF
  canvas), like the layout model's boxes.

  The regions come out as stored regions are (`GlamScribe.Volunteer.Region`):
  `bbox` `[x1, y1, x2, y2]` in full-resolution pixels, a layout `label`
  (the model's own in `raw_label`), reading `order`, `text` (nil for a
  picture), `model`, and `"source" => "model"`, which tells them from the
  layout model's boxes stored alongside.
  """

  alias GlamScribe.{HtmlText, Regions}

  @scale 1000

  @chandra_labels %{
    "Text" => "text",
    "List-Group" => "text",
    "Section-Header" => "paragraph_title",
    "Title" => "doc_title",
    "Page-Header" => "header",
    "Page-Footer" => "footer",
    "Table" => "table",
    "Caption" => "caption",
    "Footnote" => "footnote",
    "Table-Of-Contents" => "toc",
    "Bibliography" => "reference",
    "Formula" => "formula",
    "Equation-Block" => "formula",
    "Code-Block" => "algorithm",
    "Image" => "image",
    "Figure" => "image",
    "Picture" => "image",
    "Diagram" => "image",
    "Chart" => "image"
  }

  @block ~r/<div\b[^>]*\bdata-bbox="([^"]*)"[^>]*>/iu
  @label ~r/\bdata-label="([^"]*)"/iu

  @doc """
  Regions for a reading's raw output (`raw`, before its text is cleaned)
  of `page` (its `width`, `height` and `route`), or `[]` when the model
  reports none, or the page's size isn't known.
  """
  def regions(pipeline, raw, page)

  def regions("browser-chandra" <> _ = pipeline, raw, %{width: w, height: h} = page)
      when is_binary(raw) and is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    rotate = (page.route || %{})["rotate"]

    raw
    |> chandra()
    |> Enum.with_index()
    |> Enum.map(fn {b, i} ->
      %{
        "bbox" => to_page(b.box, w, h, rotate),
        "label" => Map.get(@chandra_labels, b.label, "text"),
        "raw_label" => b.label && String.slice(b.label, 0, 40),
        "order" => i,
        "text" => b.text,
        "model" => pipeline,
        "tier" => 1,
        "source" => "model"
      }
    end)
  end

  def regions(_pipeline, _raw, _page), do: []

  @doc """
  Chandra's blocks: `%{box: [x1, y1, x2, y2] (0-1000), label, text}`, in
  its reading order. A block's text is its HTML as plain text (nil for a
  picture, whose content is a description); blocks without a usable box
  are skipped.

      iex> GlamScribe.ModelBlocks.chandra(~s(<div data-bbox="10 20 500 80" data-label="Section-Header"><h2>Chapter I.</h2></div><div data-bbox="10 90 990 400" data-label="Text"><p>It was a dark<br/>night &amp; cold.</p></div><div data-bbox="100 420 900 900" data-label="Image"><img alt="a ship"/>A ship at sea.</div>))
      [
        %{box: [10, 20, 500, 80], label: "Section-Header", text: "Chapter I."},
        %{box: [10, 90, 990, 400], label: "Text", text: "It was a dark\\nnight & cold."},
        %{box: [100, 420, 900, 900], label: "Image", text: nil}
      ]
  """
  def chandra(html) when is_binary(html) do
    starts = Regex.scan(@block, html, return: :index)

    starts
    |> Enum.with_index()
    |> Enum.flat_map(fn {[{at, len}, {bat, blen}], i} ->
      upto =
        case Enum.at(starts, i + 1) do
          [{next, _} | _] -> next
          nil -> byte_size(html)
        end

      open = binary_part(html, at, len)
      body = binary_part(html, at + len, upto - at - len)
      label = with [_, l] <- Regex.run(@label, open), do: l

      case box(binary_part(html, bat, blen)) do
        nil -> []
        box -> [%{box: box, label: label, text: block_text(label, body)}]
      end
    end)
  end

  defp box(s) do
    with [_, _, _, _] = parts <- String.split(s, ~r/[\s,]+/u, trim: true),
         [x1, y1, x2, y2] <- Enum.map(parts, &number/1),
         true <- Enum.all?([x1, y1, x2, y2], &is_number/1) and x2 > x1 and y2 > y1 do
      Enum.map([x1, y1, x2, y2], &(&1 |> max(0) |> min(@scale)))
    else
      _ -> nil
    end
  end

  defp number(s) do
    case Float.parse(s) do
      {f, ""} -> if f == trunc(f), do: trunc(f), else: f
      _ -> nil
    end
  end

  defp block_text(label, body) do
    if Map.get(@chandra_labels, label) == "image" do
      nil
    else
      case HtmlText.to_text(body) do
        "" -> nil
        text -> text
      end
    end
  end

  @doc """
  A 0-1000 box on the page turned upright (by `360 - rotate` clockwise) in
  the page's own full-resolution pixels (`w` x `h`).

      iex> GlamScribe.ModelBlocks.to_page([100, 200, 500, 600], 2000, 3000, 0)
      [200, 600, 1000, 1800]
      iex> # a page lying on its side (rotate 90), read turned 270: its left half is the top
      iex> GlamScribe.ModelBlocks.to_page([0, 0, 500, 1000], 3000, 2000, 90)
      [0, 0, 3000, 1000]
  """
  def to_page(box, w, h, rotate) do
    fix = rem(360 - normal(rotate), 360)
    {tw, th} = if fix in [90, 270], do: {h, w}, else: {w, h}
    [x1, y1, x2, y2] = box

    [x1 * tw / @scale, y1 * th / @scale, x2 * tw / @scale, y2 * th / @scale]
    |> Regions.unrotate(fix, w, h)
    |> Enum.map(&round/1)
  end

  defp normal(r) when r in [0, 90, 180, 270], do: r
  defp normal(_), do: 0
end
