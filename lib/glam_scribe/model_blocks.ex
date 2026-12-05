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

  LightOnOCR-3 reports blocks when asked with the prompt `grounding`:
  `![label](x1,y1,x2,y2)` (0-1000) at the start of each block's markdown,
  on the same line (as the 1B writes it) or the line before (as its model
  card shows it). (Read with its usual empty prompt, it reports none.)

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

  # LightOnOCR-3's grounding labels ("+" marks a block continued from the
  # previous page or column)
  @lighton_labels %{
    "list" => "text",
    "code" => "algorithm",
    "image" => "image",
    "chart" => "image",
    "header_image" => "image",
    "footer_image" => "image"
  }

  @block ~r/<div\b[^>]*\bdata-bbox="([^"]*)"[^>]*>/iu
  @label ~r/\bdata-label="([^"]*)"/iu

  @doc """
  Regions for a reading's raw output (`raw`, before its text is cleaned)
  of `page` (its `width`, `height` and `route`), or `[]` when the model
  reports none, or the page's size isn't known.
  """
  def regions(pipeline, raw, page)

  def regions("browser-" <> model = pipeline, raw, %{width: w, height: h} = page)
      when is_binary(raw) and is_integer(w) and is_integer(h) and w > 0 and h > 0 do
    rotate = (page.route || %{})["rotate"]

    {blocks, labels} =
      cond do
        String.starts_with?(model, "chandra") -> {chandra(raw), @chandra_labels}
        String.starts_with?(model, "lighton") -> {lighton(raw), @lighton_labels}
        true -> {[], %{}}
      end

    blocks
    |> Enum.with_index()
    |> Enum.map(fn {b, i} ->
      %{
        "bbox" => to_page(b.box, w, h, rotate),
        "label" => label(labels, b.label),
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

  # Chandra's labels are mapped; LightOn's are ours already, but for a few
  defp label(labels, nil), do: Map.get(labels, nil, "text")

  defp label(labels, l) do
    bare = String.trim_trailing(l, "+")

    cond do
      Map.has_key?(labels, bare) -> labels[bare]
      labels == @lighton_labels and GlamScribe.Layout.text_label?(bare) -> bare
      true -> "text"
    end
  end

  @grounding ~r/^!\[([A-Za-z_]+\+?)\]\(\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*,\s*(\d+(?:\.\d+)?)\s*\)[ \t]*/mu

  @doc ~S"""
  LightOnOCR-3's grounding blocks: `%{box, label, text}` as for `chandra/1`,
  the text a block's markdown (nil for a picture or chart, whose content is
  a description or extracted data). `[]` for a reading without them.

      iex> GlamScribe.ModelBlocks.lighton("![title](80,70,920,140)\n# Report\n\n![text](80,175,920,225)\nRevenue rose.\n\n![image](100,300,900,700)\nA bar chart.")
      [
        %{box: [80, 70, 920, 140], label: "title", text: "# Report"},
        %{box: [80, 175, 920, 225], label: "text", text: "Revenue rose."},
        %{box: [100, 300, 900, 700], label: "image", text: nil}
      ]
      iex> GlamScribe.ModelBlocks.lighton("![header](150,33,389,85) Carl Van Doren\n\n![text](148,170,949,577) Washington's crossing")
      [
        %{box: [150, 33, 389, 85], label: "header", text: "Carl Van Doren"},
        %{box: [148, 170, 949, 577], label: "text", text: "Washington's crossing"}
      ]
      iex> GlamScribe.ModelBlocks.lighton("Plain text, read without grounding.")
      []
  """
  def lighton(text) when is_binary(text) do
    text = drop_partial_box(text)
    starts = Regex.scan(@grounding, text, return: :index)

    starts
    |> Enum.with_index()
    |> Enum.flat_map(fn {[{at, len}, l | coords], i} ->
      upto =
        case Enum.at(starts, i + 1) do
          [{next, _} | _] -> next
          nil -> byte_size(text)
        end

      label = binary_part(text, elem(l, 0), elem(l, 1))
      body = text |> binary_part(at + len, upto - at - len) |> String.trim()

      case coords
           |> Enum.map(fn {a, n} -> binary_part(text, a, n) end)
           |> Enum.join(" ")
           |> box() do
        nil -> []
        box -> [%{box: box, label: label, text: lighton_block_text(label, body)}]
      end
    end)
  end

  # a reading cut off by the token limit can end inside a block's box line
  # (`![title](396,612,603,6`): not text
  @partial_box ~r/\s*!\[[A-Za-z_]*\+?(\]\([\d.,\s]*)?\]?\z/u
  defp drop_partial_box(text), do: Regex.replace(@partial_box, text, "")

  defp lighton_block_text(label, body) do
    if Map.get(@lighton_labels, String.trim_trailing(label, "+")) == "image" or body == "",
      do: nil,
      else: body
  end

  @doc ~S"""
  The text of a LightOnOCR-3 reading: with grounding, its blocks' text in
  order (pictures' descriptions and charts' data left out, as are any
  blocks' box lines); without, as it is.

      iex> GlamScribe.ModelBlocks.lighton_text("Intro.\n\n![text](80,175,920,225)\nRevenue rose.\n\n![image](1,2,3,4)\nA chart.\n\n![page_number](450,950,550,980)\n12")
      "Intro.\n\nRevenue rose.\n\n12"
      iex> GlamScribe.ModelBlocks.lighton_text("No boxes here.")
      "No boxes here."
      iex> # cut off by the token limit inside a box line
      iex> GlamScribe.ModelBlocks.lighton_text("![text](80,175,920,225) Revenue rose.\n\n![title](396,612,603,6")
      "Revenue rose."
      iex> GlamScribe.ModelBlocks.lighton_text("Revenue rose.\n\n![tit")
      "Revenue rose."
  """
  def lighton_text(text) when is_binary(text) do
    text = drop_partial_box(text)

    case Regex.run(@grounding, text, return: :index) do
      nil ->
        text

      [{first, _} | _] ->
        before = text |> binary_part(0, first) |> String.trim()

        blocks =
          Regex.split(@grounding, binary_part(text, first, byte_size(text) - first),
            include_captures: true
          )
          |> Enum.drop(1)
          |> Enum.chunk_every(2)
          # (a split keeps the text after each box line, "" at the end)
          |> Enum.flat_map(fn [line, body] ->
            [_, label | _] = Regex.run(@grounding, line)
            body = String.trim(body)
            if lighton_block_text(label, body), do: [body], else: []
          end)

        [before | blocks] |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")
    end
  end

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
