defmodule GlamScribe.IIIF.Transcription do
  @moduledoc """
  An item's OCR as annotations on the *source* manifest's canvases
  (`GlamScribe.IIIF.Annotations.transcription/3`), as JSON, for the
  endpoints that serve it by our item id and by source manifest or canvas.
  """
  alias GlamScribe.{Dataset, ResponseCache}
  alias GlamScribe.IIIF.Annotations
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribeWeb.DataLinks

  @doc """
  The item's AnnotationCollection as JSON. `fresh` is
  `GlamScribe.Dataset.item_freshness/1`'s answer; the body is kept in
  `GlamScribe.ResponseCache` under it, so repeat requests for an unchanged
  item don't read its pages.
  """
  def collection_json(%Item{id: id} = item, fresh) do
    settled? = ResponseCache.settled?(fresh.last_modified)

    ResponseCache.fetch({:transcription, id}, {fresh.last_modified, fresh.pages}, fn ->
      {if(settled?, do: :cache, else: :nocache),
       id
       |> DataLinks.iiif_base()
       |> Annotations.transcription(label(item), Dataset.item_records(id))
       |> Jason.encode!()}
    end)
  end

  @doc """
  A finished page's annotations, on its source canvas, as an AnnotationPage
  with the id `page_id` (the address it was asked for), `partOf` the item's
  transcription and without `next` / `prev`: a viewer that follows `next`
  from a page a canvas references would otherwise fetch the whole book.
  """
  def canvas_page(%Item{} = item, %Page{} = page, page_id) do
    base = DataLinks.iiif_base(item.id)

    %{
      "@context" => Annotations.iiif_context(),
      "id" => page_id,
      "type" => "AnnotationPage",
      "partOf" => [
        %{
          "id" => Annotations.transcription_id(base),
          "type" => "AnnotationCollection",
          "label" => %{"none" => [label(item)]}
        }
      ],
      "items" => Annotations.annotations(base, Dataset.record(item, page), target: page.canvas_id)
    }
  end

  @doc "An empty AnnotationPage: the answer for a canvas we haven't read."
  def empty_page(page_id) do
    %{
      "@context" => Annotations.iiif_context(),
      "id" => page_id,
      "type" => "AnnotationPage",
      "items" => []
    }
  end

  @doc "An empty AnnotationCollection: the answer for a manifest we don't have."
  def empty_collection(id) do
    %{
      "@context" => Annotations.iiif_context(),
      "id" => id,
      "type" => "AnnotationCollection",
      "total" => 0
    }
  end

  defp label(%Item{id: id, label: label}), do: "OCR of #{label || id} (GlamScribe)"
end
