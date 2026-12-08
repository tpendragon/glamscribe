defmodule GlamScribeWeb.TranscriptionTest do
  # the response cache is global
  use GlamScribeWeb.ConnCase, async: false

  import Ecto.Query
  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Repo, ResponseCache}
  alias GlamScribe.Library.Page

  @iiif ~s(application/ld+json; profile="http://iiif.io/api/presentation/3/context.json")

  setup do
    ResponseCache.clear()
    item = insert_item()
    [p0, p1] = insert_pages(item)
    %{item: item, p0: p0, p1: p1}
  end

  defp base(id), do: GlamScribeWeb.DataLinks.iiif_base(id)

  test "the AnnotationCollection counts every annotation and links first/last pages", %{
    conn: conn,
    item: item
  } do
    conn = get(conn, ~p"/iiif/items/#{item.id}/transcription.json")
    body = json_response(conn, 200)

    assert get_resp_header(conn, "content-type") == [@iiif]
    assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
    assert [_] = get_resp_header(conn, "etag")

    assert body["@context"] == "http://iiif.io/api/presentation/3/context.json"
    assert body["type"] == "AnnotationCollection"
    assert body["id"] == base(item.id) <> "/transcription.json"
    assert body["label"] == %{"none" => ["OCR of #{item.label} (GlamScribe)"]}
    # page 0: three regions with text; page 1: read whole, one annotation
    assert body["total"] == 4

    assert body["first"] == %{
             "id" => base(item.id) <> "/transcription/canvas/0/annotations.json",
             "type" => "AnnotationPage"
           }

    assert body["last"]["id"] == base(item.id) <> "/transcription/canvas/1/annotations.json"
  end

  test "a page's annotations target the source manifest's canvas, in its pixel space", %{
    conn: conn,
    item: item,
    p0: p0,
    p1: p1
  } do
    page =
      conn
      |> get(~p"/iiif/items/#{item.id}/transcription/canvas/0/annotations.json")
      |> json_response(200)

    assert page["type"] == "AnnotationPage"

    assert page["partOf"] == [
             %{"id" => base(item.id) <> "/transcription.json", "type" => "AnnotationCollection"}
           ]

    assert length(page["items"]) == 3

    for a <- page["items"] do
      assert a["motivation"] == "supplementing"
      assert String.starts_with?(a["target"], p0.canvas_id <> "#xywh=")
      assert String.starts_with?(a["id"], base(item.id) <> "/transcription/canvas/0/annotation/")
    end

    # the same boxes as the fork's annotations, only the canvas differs
    fork =
      build_conn()
      |> get(~p"/iiif/items/#{item.id}/canvas/0/annotations.json")
      |> json_response(200)

    frag = fn t -> t |> String.split("#") |> List.last() end

    assert Enum.map(page["items"], &frag.(&1["target"])) ==
             Enum.map(fork["items"], &frag.(&1["target"]))

    assert Enum.map(page["items"], & &1["body"]) == Enum.map(fork["items"], & &1["body"])

    refute Map.has_key?(page, "prev")
    assert page["next"]["id"] == base(item.id) <> "/transcription/canvas/1/annotations.json"

    last =
      build_conn()
      |> get(~p"/iiif/items/#{item.id}/transcription/canvas/1/annotations.json")
      |> json_response(200)

    assert [%{"target" => target}] = last["items"]
    assert target == p1.canvas_id
    assert last["prev"]["id"] == page["id"]
    refute Map.has_key?(last, "next")
  end

  test "next/prev skip canvases not read yet; an unread canvas's page is empty", %{
    conn: conn,
    item: item,
    p1: p1
  } do
    Repo.insert!(%{p1 | id: nil, canvas_index: 2, canvas_id: p1.canvas_id <> "x"})
    Repo.update!(Ecto.Changeset.change(p1, status: "pending"))

    first =
      conn
      |> get(~p"/iiif/items/#{item.id}/transcription/canvas/0/annotations.json")
      |> json_response(200)

    assert first["next"]["id"] =~ "/transcription/canvas/2/annotations.json"

    unread =
      build_conn()
      |> get(~p"/iiif/items/#{item.id}/transcription/canvas/1/annotations.json")
      |> json_response(200)

    assert unread["items"] == []
    assert unread["prev"]["id"] =~ "/canvas/0/"
    assert unread["next"]["id"] =~ "/canvas/2/"

    coll =
      build_conn() |> get(~p"/iiif/items/#{item.id}/transcription.json") |> json_response(200)

    assert coll["last"]["id"] =~ "/transcription/canvas/2/annotations.json"
  end

  test "an item with nothing read has an empty collection, without first/last", %{
    conn: conn,
    item: item
  } do
    Repo.update_all(from(p in Page, where: p.item_id == ^item.id), set: [status: "pending"])

    body = conn |> get(~p"/iiif/items/#{item.id}/transcription.json") |> json_response(200)
    assert body["total"] == 0
    refute Map.has_key?(body, "first")
    refute Map.has_key?(body, "last")
  end

  test "unknown items, canvases and gold items are 404s", %{conn: conn, item: item} do
    assert conn |> get(~p"/iiif/items/nope/transcription.json") |> json_response(404)

    assert build_conn()
           |> get(~p"/iiif/items/#{item.id}/transcription/canvas/9/annotations.json")
           |> json_response(404)

    assert build_conn()
           |> get(~p"/iiif/items/#{item.id}/transcription/canvas/x/annotations.json")
           |> json_response(404)

    Repo.update!(Ecto.Changeset.change(item, status: "gold"))

    assert build_conn()
           |> get(~p"/iiif/items/#{item.id}/transcription.json")
           |> json_response(404)
  end
end
