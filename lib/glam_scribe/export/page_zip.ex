defmodule GlamScribe.Export.PageZip do
  @moduledoc """
  A zip of an item's OCR in a page format, one file per finished page with
  text: ALTO (`GlamScribe.Export.Alto`, `0001.xml`) or hOCR
  (`GlamScribe.Export.Hocr`, `0001.html`). Files are named by canvas number
  counted from 1 and zero-padded to four digits (`0001` is canvas 0, the
  item's first; `PHYSICAL_IMG_NR` in ALTO says the same, hOCR's `ppageno`
  counts from 0 like the canvases). Pages without text (not read yet, or
  blank) are left out, so a gap in the numbering is a page with no OCR.

  The records are read in short batches (`GlamScribe.Dataset.record_batches/2`)
  and each page's document written to a scratch directory as it is built,
  so a long item is never held in memory whole; `:zip` then compresses the
  files into `path`.
  """

  alias GlamScribe.Dataset
  alias GlamScribe.Export.{Alto, Hocr}

  @batch 50

  @type format :: :alto | :hocr

  @doc """
  The zip entry name for canvas `index`.

      iex> GlamScribe.Export.PageZip.entry_name(0, :alto)
      "0001.xml"
      iex> GlamScribe.Export.PageZip.entry_name(41, :hocr)
      "0042.html"
  """
  def entry_name(index, format),
    do: (index + 1) |> Integer.to_string() |> String.pad_leading(4, "0") |> Kernel.<>(ext(format))

  defp ext(:alto), do: ".xml"
  defp ext(:hocr), do: ".html"

  defp document(:alto, record), do: Alto.document(record)
  defp document(:hocr, record), do: Hocr.document(record)

  @doc """
  Write the zip of `item_id`'s OCR in `format` to `path`:
  `{:ok, page_count}`. The scratch directory `path <> ".d"` is removed
  afterwards.
  """
  @spec write(String.t(), Path.t(), format) :: {:ok, non_neg_integer}
  def write(item_id, path, format) do
    dir = path <> ".d"
    File.mkdir_p!(dir)

    try do
      names =
        [item_id]
        |> Dataset.record_batches(@batch)
        |> Stream.flat_map(& &1)
        |> Stream.reject(&(&1["text"] in [nil, ""]))
        |> Enum.map(fn record ->
          name = entry_name(record["canvas_index"], format)
          File.write!(Path.join(dir, name), document(format, record))
          String.to_charlist(name)
        end)

      {:ok, _} = :zip.create(String.to_charlist(path), names, cwd: String.to_charlist(dir))
      {:ok, length(names)}
    after
      File.rm_rf!(dir)
    end
  end
end
