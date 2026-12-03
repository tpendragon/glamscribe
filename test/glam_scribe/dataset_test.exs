defmodule GlamScribe.DatasetTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{Dataset, JSONSchema, QueryCounter, Repo}
  alias GlamScribe.Library.Page

  doctest GlamScribe.Dataset
  doctest GlamScribe.LanguageTags

  @schema_path Path.expand("../../priv/static/schema/glam_scribe.page.v2.json", __DIR__)
  @schema @schema_path |> File.read!() |> Jason.decode!()

  setup do
    item = insert_item()
    pages = insert_pages(item)
    %{item: item, pages: pages}
  end

  defp records(item), do: Dataset.item_records(item.id)

  test "every record has exactly the documented keys", %{item: item} do
    for r <- records(item) do
      assert Enum.sort(Map.keys(r)) == Enum.sort(@schema["required"])
      assert Enum.sort(Map.keys(r)) == Enum.sort(Map.keys(@schema["properties"]))

      assert Enum.sort(Map.keys(r["provenance"])) ==
               Enum.sort(@schema["$defs"]["provenance"]["required"])

      for reg <- r["regions"],
          do:
            assert(Enum.sort(Map.keys(reg)) == Enum.sort(@schema["$defs"]["region"]["required"]))
    end
  end

  test "every emitted record validates against the JSON Schema", %{item: item} do
    # plus the odd shapes: unknown size, no route, no reader, coordinator-made
    Repo.insert!(%Page{
      item_id: item.id,
      canvas_index: 2,
      status: "done",
      pipeline: "volunteer:none",
      text: "",
      route: %{"pipeline" => "none", "reason" => "blank page", "has_text" => false}
    })

    Repo.insert!(%Page{
      item_id: item.id,
      canvas_index: 3,
      status: "done",
      pipeline: "auto",
      width: 100,
      height: 100,
      text: "x",
      regions: [%{"bbox" => [0, 0, 50, 50], "label" => "text", "text" => "x", "order" => -1}],
      stats: %{"elapsed_ms" => 5.6, "layout_model" => "pp", "tiers_used" => %{"1" => 1}}
    })

    rs = records(item)
    assert length(rs) == 4

    for r <- rs do
      line = Jason.encode!(r) |> Jason.decode!()

      assert JSONSchema.validate(@schema, line) == :ok,
             inspect(JSONSchema.validate(@schema, line))
    end
  end

  test "the validator catches what the schema forbids" do
    assert {:error, errors} = JSONSchema.validate(@schema, %{"schema" => "glam_scribe.page/1"})
    assert Enum.any?(errors, &(&1 =~ "missing text"))
    assert Enum.any?(errors, &(&1 =~ "expected \"glam_scribe.page/2\""))
  end

  test "identity, text and language fields", %{item: item} do
    [r0, r1] = records(item)

    assert r0["schema"] == "glam_scribe.page/2"
    assert r0["record_id"] == "#{item.id}/0"
    assert r0["item_label"] == item.label
    # GlamScribe's manifest, never the source's (scrapers)
    assert r0["manifest_url"] == GlamScribeWeb.DataLinks.manifest(item.id)
    refute Jason.encode!(r0) =~ item.manifest_url
    assert r0["canvas_label"] == "[1]"
    assert r0["languages"] == ["el"]
    assert r0["language_name"] == "Greek, Modern (1453-)"
    assert r0["scripts"] == ["Grek"]
    # reading order, page number dropped, figure has no text
    assert r0["text"] == "Ἡ Καθημερινή\n\nΔεύτερη παράγραφος."
    assert r0["text_sha256"] == :crypto.hash(:sha256, r0["text"]) |> Base.encode16(case: :lower)
    assert r0["updated_at"] =~ ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/

    # whole-page reading: page text, leading page number stripped; scripts from the item
    assert r1["text"] == "Σελίδα δύο."
    assert r1["scripts"] == ["Grek"]
  end

  test "regions: reading order renumbered, corner boxes converted to [x, y, w, h]", %{item: item} do
    [r0 | _] = records(item)

    assert [
             %{"id" => "r0", "label" => "title", "order" => 0, "bbox" => [100, 100, 3800, 700]},
             %{
               "id" => "r1",
               "label" => "text",
               "order" => 1,
               "bbox" => [100, 901, 3800, 1099],
               "confidence" => conf,
               "layout_score" => 0.91,
               "model" => "browser-glm"
             },
             # clamped to the 4000 px width
             %{
               "id" => "r2",
               "label" => "figure",
               "bbox" => [500, 2100, 3500, 2900],
               "text" => nil
             },
             %{"id" => "r3", "label" => "page_number", "text" => "1"}
           ] = r0["regions"]

    assert_in_delta conf, :math.exp(-0.1), 0.0001
    assert Enum.at(r0["regions"], 0)["confidence"] == nil
  end

  test "regions in a box that is missing or malformed get an empty box" do
    assert Dataset.xywh(nil, 10, 10) == [0, 0, 0, 0]
    assert Dataset.xywh([5, 5, 1, 1], nil, nil) == [5, 5, 0, 0]
  end

  test "provenance is an allowlist: no worker names or routers", %{item: item} do
    [r0, r1] = records(item)
    json = Jason.encode!([r0, r1])

    refute json =~ "alice"
    refute json =~ "bob"
    refute json =~ "carol"
    refute json =~ "routed_by"

    assert r0["provenance"] == %{
             "pipeline" => "volunteer:browser-glm",
             "worker_type" => "browser",
             "models" => ["browser-glm"],
             "layout_model" => "pp_doclayout_v3",
             "runtime" => "onnxruntime-web",
             "client" => nil,
             "route" => %{
               "pipeline" => "browser-glm",
               "reason" => "Greek print",
               "scripts" => ["greek"],
               "language" => "Greek, Modern (1453-)",
               "rotate" => 0
             },
             "contributions" => 2,
             "elapsed_ms" => 1234
           }

    assert r1["provenance"]["worker_type"] == "cli"
    assert r1["provenance"]["client"] == "glam_scribe/0.1.0"
    assert r1["provenance"]["models"] == ["glm-ocr-gguf"]
    assert r1["provenance"]["route"] == nil
  end

  test "worker_type by pipeline" do
    assert Dataset.worker_type("volunteer:none", %{}) == nil
    assert Dataset.worker_type("volunteer:x", %{}) == "browser"
    assert Dataset.worker_type("volunteer:x", %{"client" => "glam_scribe/1"}) == "cli"
    assert Dataset.worker_type("auto", %{}) == "coordinator"
    assert Dataset.worker_type(nil, %{}) == nil
  end

  test "only finished pages are published; unknown items are nil", %{item: item, pages: [p0, _]} do
    p0 |> Ecto.Changeset.change(status: "processing") |> Repo.update!()
    assert [%{"canvas_index" => 1}] = records(item)
    assert Dataset.item_records("nope") == nil
  end

  test "canvas_record", %{item: item, pages: [p0, _]} do
    assert {:ok, %{"canvas_index" => 0}} = Dataset.canvas_record(item, 0)
    assert :error = Dataset.canvas_record(item, 7)
    p0 |> Ecto.Changeset.change(status: "offered") |> Repo.update!()
    assert {:ok, nil} = Dataset.canvas_record(item, 0)
  end

  test "item_freshness: page count and newest timestamp", %{item: item, pages: [p0, _]} do
    later = ~N[2030-01-01 00:00:00]
    p0 |> Ecto.Changeset.change(updated_at: later) |> Repo.update!()

    assert %{pages: 2, last_modified: ^later, item: %{id: id}} = Dataset.item_freshness(item.id)
    assert id == item.id
    assert Dataset.item_freshness("nope") == nil
  end

  test "record_batches: by item id, then canvas; keyset batches outside a transaction",
       %{item: item} do
    other = insert_item(id: "other-item", manifest_url: "https://example.org/m2")

    Repo.insert!(%Page{item_id: other.id, canvas_index: 0, status: "done", text: "o"})
    Repo.insert!(%Page{item_id: other.id, canvas_index: 1, status: "pending"})
    Repo.insert!(%Page{item_id: other.id, canvas_index: 2, status: "done", text: "p"})

    ids = [other.id, item.id, "missing"]
    all = ["#{item.id}/0", "#{item.id}/1", "other-item/0", "other-item/2"]

    for size <- [1, 2, 3, 4, 500] do
      batches = Dataset.record_batches(ids, size) |> Enum.to_list()
      assert Enum.all?(batches, &(length(&1) <= size))
      assert batches |> List.flatten() |> Enum.map(& &1["record_id"]) == all
    end

    # one query per batch (+1 for the empty page that ends an exact fit)
    {_, queries} =
      QueryCounter.count(fn -> ids |> Dataset.record_batches(2) |> Enum.to_list() end)

    assert length(queries) == 3

    refute Repo.in_transaction?()
    assert Dataset.record_batches([], 10) |> Enum.to_list() == []
    assert [batch] = ids |> Dataset.record_batches() |> Enum.to_list()
    assert length(batch) == 4
  end

  test "records_fingerprint changes with finished pages and items, not otherwise",
       %{item: item, pages: [p0, _]} do
    fp = Dataset.records_fingerprint([item.id])
    assert fp == Dataset.records_fingerprint([item.id])
    assert fp != Dataset.records_fingerprint([item.id, "other"])

    p0 |> Ecto.Changeset.change(updated_at: ~N[2030-01-01 00:00:00]) |> Repo.update!()
    fp2 = Dataset.records_fingerprint([item.id])
    assert fp2 != fp

    p0 |> Ecto.Changeset.change(status: "offered") |> Repo.update!()
    assert Dataset.records_fingerprint([item.id]) not in [fp, fp2]
  end

  test "item_freshness: an item with no finished pages dates from the item", %{item: item} do
    Repo.update_all(Page, set: [status: "pending"])
    assert %{pages: 0, last_modified: lm} = Dataset.item_freshness(item.id)
    assert lm == item.updated_at
  end

  test "record/2 on unsaved pages: no timestamps, unordered regions, model names in stats" do
    item = %GlamScribe.Library.Item{id: "i", route: %{"language" => ["English", "French"]}}

    page = %Page{
      canvas_index: 0,
      text: "a b",
      regions: [
        %{"bbox" => [0, 0, 1, 1], "label" => "text", "order" => 5, "model" => "m1"},
        %{"bbox" => [0, 2, 1, 3], "label" => "text"}
      ],
      stats: %{"models" => ["m2", %{"name" => "m3"}]}
    }

    r = Dataset.record(item, page)
    assert r["created_at"] == nil and r["updated_at"] == nil
    assert r["languages"] == ["en", "fr"]
    # a region without a stored order sorts by its position
    assert [%{"bbox" => [0, 2, 1, 1]}, %{"model" => "m1"}] = r["regions"]
    assert r["provenance"]["models"] == ["m1", "m2", "m3"]
  end
end
