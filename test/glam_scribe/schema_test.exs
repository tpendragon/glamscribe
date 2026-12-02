defmodule GlamScribe.SchemaTest do
  @moduledoc "Postgres column choices the app relies on."
  use GlamScribe.DataCase, async: true

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}

  defp item(attrs \\ %{}) do
    Repo.insert!(
      struct(
        %Item{id: "i1", label: "Book", manifest_url: "https://example.org/m.json"},
        attrs
      )
    )
  end

  test "labels, item ids and IIIF URLs longer than 255 characters fit" do
    long = String.duplicate("x", 600)
    item(%{id: long, label: long, manifest_url: "https://example.org/" <> long})

    page =
      Repo.insert!(%Page{
        item_id: long,
        canvas_index: 0,
        canvas_id: long,
        label: long,
        image_service: long
      })

    assert Repo.reload!(page).image_service == long
  end

  test "region lists are one jsonb array and round-trip as maps" do
    item()
    regions = [%{"bbox" => [1, 2, 3, 4], "text" => "a"}, %{"bbox" => [5, 6, 7, 8]}]
    page = Repo.insert!(%Page{item_id: "i1", canvas_index: 0, regions: regions})

    assert Repo.reload!(page).regions == regions

    %{rows: [[type, len]]} =
      Repo.query!("SELECT jsonb_typeof(regions), jsonb_array_length(regions) FROM pages")

    assert {type, len} == {"array", 2}
  end

  test "a JSON null route counts as unrouted, like SQL NULL" do
    item(%{pipeline: "auto"})

    for i <- 0..1, do: Repo.insert!(%Page{item_id: "i1", canvas_index: i, status: "offered"})

    Repo.query!("UPDATE pages SET route = 'null'::jsonb WHERE canvas_index = 0")
    assert Volunteer.demand().to_route == 2

    Repo.update_all(Page, set: [route: %{"pipeline" => "glm", "reason" => "print"}])
    assert Volunteer.demand().to_route == 0
    assert [%{pipeline: "glm", waiting: 2}] = Volunteer.demand().pipelines
  end
end
