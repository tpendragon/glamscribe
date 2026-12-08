defmodule GlamScribe.Export.AltoZip do
  @moduledoc """
  A zip of an item's ALTO (`GlamScribe.Export.Alto`), one file per finished
  page with text, named by canvas number counted from 1 and zero-padded to
  four digits (`0001.xml` is canvas 0, the item's first; `PHYSICAL_IMG_NR`
  inside says the same). Pages without text (not read yet, or blank) are
  left out, so a gap in the numbering is a page with no OCR.

  The records are read in short batches (`GlamScribe.Dataset.record_batches/2`)
  and each page's ALTO written to a scratch directory as it is built, so a
  long item is never held in memory whole; `:zip` then compresses the files
  into `path`.
  """

  alias GlamScribe.Dataset
  alias GlamScribe.Export.Alto

  @batch 50

  @doc "The zip entry name for canvas `index`."
  def entry_name(index),
    do: (index + 1) |> Integer.to_string() |> String.pad_leading(4, "0") |> Kernel.<>(".xml")

  @doc """
  Write the zip of `item_id`'s ALTO to `path`: `{:ok, page_count}`. The
  scratch directory `path <> ".d"` is removed afterwards.
  """
  def write(item_id, path) do
    dir = path <> ".d"
    File.mkdir_p!(dir)

    try do
      names =
        [item_id]
        |> Dataset.record_batches(@batch)
        |> Stream.flat_map(& &1)
        |> Stream.reject(&(&1["text"] in [nil, ""]))
        |> Enum.map(fn record ->
          name = entry_name(record["canvas_index"])
          File.write!(Path.join(dir, name), Alto.document(record))
          String.to_charlist(name)
        end)

      {:ok, _} = :zip.create(String.to_charlist(path), names, cwd: String.to_charlist(dir))
      {:ok, length(names)}
    after
      File.rm_rf!(dir)
    end
  end
end
