defmodule OcrRunner.Dataset do
  @moduledoc """
  The published dataset format: one JSON record per finished page.

      %{
        "schema" => "ocr_runner.page/1",
        "item_id", "manifest_url", "canvas_id", "canvas_index", "label",
        "image_service", "width", "height",
        "text"     => reading text (page numbers removed),
        "regions"  => [%{"bbox" => [x, y, w, h], "label", "order", "text"}],
        "pipeline" => "auto" | "volunteer:auto" | ...,
        "provenance" => models, route, worker, timings,
        "updated_at"
      }

  Coordinates are in full-resolution image pixels of `image_service`, so a
  region can be fetched as `\#{image_service}/x,y,w,h/full/0/default.jpg`.
  """

  import Ecto.Query
  alias OcrRunner.{Repo, Library}
  alias OcrRunner.Library.{Item, Page}

  @schema "ocr_runner.page/1"
  @region_keys ~w(bbox label order text model)
  @provenance_drop ~w(regions text)

  @doc "Records for an item's finished pages, or nil if the item doesn't exist."
  def item_records(item_id) do
    case Repo.get(Item, item_id) do
      nil ->
        nil

      item ->
        from(p in Page,
          where: p.item_id == ^item_id and p.status == "done",
          order_by: p.canvas_index
        )
        |> Repo.all()
        |> Enum.map(&record(item, &1))
    end
  end

  @doc "One dataset record."
  def record(%Item{} = item, %Page{} = page) do
    %{
      "schema" => @schema,
      "item_id" => item.id,
      "manifest_url" => item.manifest_url,
      "canvas_id" => page.canvas_id,
      "canvas_index" => page.canvas_index,
      "label" => page.label,
      "image_service" => page.image_service,
      "width" => page.width,
      "height" => page.height,
      "text" => Library.reading_text(page),
      "regions" => Enum.map(page.regions || [], &Map.take(&1, @region_keys)),
      "pipeline" => page.pipeline,
      "provenance" => Map.drop(page.stats || %{}, @provenance_drop),
      "updated_at" => page.updated_at && NaiveDateTime.to_iso8601(page.updated_at)
    }
  end
end
