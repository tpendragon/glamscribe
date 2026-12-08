defmodule GlamScribe.CollectionExportsTest do
  # app env (the exports dir): not async
  use GlamScribe.DataCase, async: false
  use Oban.Testing, repo: GlamScribe.Repo
  use GlamScribe.HTTPStub

  import GlamScribe.DatasetFixtures

  alias GlamScribe.{CollectionExports, JSONSchema, Library, S3Stub}
  alias GlamScribe.Library.{Collection, CollectionItem, Page}
  alias GlamScribe.Workers.ExportCollection

  @schema "../../priv/static/schema/glam_scribe.page.v2.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  setup do
    dir =
      Path.join(System.tmp_dir!(), "glam_scribe_exports_#{System.unique_integer([:positive])}")

    put_env(:collection_exports_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)

    item = insert_item()
    insert_pages(item)
    other = insert_item(id: "other-item", manifest_url: "https://example.org/m2", route: %{})
    Repo.insert!(%Page{item_id: other.id, canvas_index: 0, status: "done", text: "other"})
    Repo.insert!(%Page{item_id: other.id, canvas_index: 1, status: "offered"})

    c =
      Repo.insert!(%Collection{
        slug: "greek-papers",
        title: "Greek papers",
        filter: "Greek papers"
      })

    for id <- [item.id, other.id],
        do: Repo.insert!(%CollectionItem{collection_id: c.id, item_id: id})

    %{collection: c, item: item, dir: dir}
  end

  defdelegate put_env(key, value), to: GlamScribe.TestEnv

  defp sha(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp touch_page(item, text) do
    Repo.get_by!(Page, item_id: item.id, canvas_index: 1)
    |> Ecto.Changeset.change(
      text: text,
      updated_at: NaiveDateTime.add(~N[2030-01-01 00:00:00], System.unique_integer([:positive]))
    )
    |> Repo.update!()
  end

  defp gz_path(dir, export), do: Path.join(dir, export.gz.key)

  describe "generate/2 (local disk)" do
    test "writes the records as gzipped JSON Lines only, described on the row", %{
      collection: c,
      item: item,
      dir: dir
    } do
      assert CollectionExports.current(c) == :none
      assert {:ok, export} = CollectionExports.generate(c)

      gz = File.read!(gz_path(dir, export))
      body = :zlib.gunzip(gz)
      records = body |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)

      assert Enum.map(records, & &1["record_id"]) == [
               "#{item.id}/0",
               "#{item.id}/1",
               "other-item/0"
             ]

      for r <- records, do: assert(JSONSchema.validate(@schema, r) == :ok)

      assert export.records == 3
      assert export.items == 2
      assert export.jsonl.bytes == byte_size(body)
      assert export.jsonl.sha256 == sha(body)
      assert export.gz.key =~ ~r/^collection-#{c.id}-\d+-\d+\.jsonl\.gz$/

      # only the gzipped file on disk: no uncompressed copy, no metadata file
      assert File.ls!(dir) == [export.gz.key]

      assert export.gz.bytes == byte_size(gz)
      assert export.gz.sha256 == sha(gz)

      # the row says what the current export is
      row = Repo.reload!(c)
      assert row.export["gz"]["key"] == export.gz.key
      assert row.export["previous"] == nil
      assert CollectionExports.current(row) == {:ok, export}
      assert CollectionExports.current(c.id) == {:ok, export}
      assert CollectionExports.current({:collection, c.id}) == {:ok, export}
    end

    test "small batches give the same file", %{collection: c} do
      {:ok, big} = CollectionExports.generate(c)
      put_env(CollectionExports, batch_size: 1)
      {:ok, small} = CollectionExports.generate(c, force: true)
      assert small.jsonl.sha256 == big.jsonl.sha256
      assert small.gz.key != big.gz.key
    end

    test "unchanged records write nothing; changes write a new generation", %{
      collection: c,
      item: item,
      dir: dir
    } do
      {:ok, first} = CollectionExports.generate(c)
      assert {:unchanged, ^first} = CollectionExports.generate(c)

      touch_page(item, "second")
      {:ok, second} = CollectionExports.generate(c)
      assert second.jsonl.sha256 != first.jsonl.sha256
      # the previous generation is kept for requests already under way
      assert File.exists?(gz_path(dir, first))
      assert Repo.reload!(c).export["previous"] == first.gz.key

      touch_page(item, "third")
      {:ok, third} = CollectionExports.generate(c)
      refute File.exists?(gz_path(dir, first))

      assert dir |> File.ls!() |> Enum.sort() == Enum.sort([second.gz.key, third.gz.key])
    end

    test "a missing file or broken row counts as no export", %{collection: c, dir: dir} do
      {:ok, export} = CollectionExports.generate(c)
      File.rm!(gz_path(dir, export))
      assert CollectionExports.current(c.id) == :none

      # regenerated even though the records are the same
      assert {:ok, again} = CollectionExports.generate(Repo.reload!(c))
      assert again.gz.key != export.gz.key

      for broken <- [
            %{"jsonl" => 1},
            %{"jsonl" => %{}, "gz" => %{"key" => "k"}, "generated_at" => "yesterday"},
            %{"jsonl" => %{}, "gz" => %{"key" => nil}, "generated_at" => "2030-01-01T00:00:00"}
          ] do
        Repo.update_all(Collection, set: [export: broken])
        assert CollectionExports.current(c.id) == :none
      end
    end

    test "the default directory is under tmp" do
      Application.delete_env(:glam_scribe, :collection_exports_dir)
      assert CollectionExports.dir() == Path.join(System.tmp_dir!(), "glam_scribe_exports")
    end
  end

  describe "generate/2 (object storage)" do
    setup do
      %{bucket: S3Stub.start()}
    end

    test "uploads the file, then records it on the row; no local file stays", %{
      collection: c,
      bucket: bucket,
      dir: dir
    } do
      assert {:ok, export} = CollectionExports.generate(c)
      object = "exports/" <> export.gz.key
      assert %{^object => gz} = S3Stub.objects(bucket)
      assert sha(gz) == export.gz.sha256 and byte_size(gz) == export.gz.bytes
      assert export.records == 3
      assert File.ls!(dir) == []

      assert [%{method: "PUT"}] = S3Stub.requests(bucket)
      assert Repo.reload!(c).export["gz"]["key"] == export.gz.key
      assert CollectionExports.current(c.id) == {:ok, export}
    end

    test "keeps the previous generation, deletes the one before", %{
      collection: c,
      item: item,
      bucket: bucket
    } do
      {:ok, first} = CollectionExports.generate(c)
      touch_page(item, "second")
      {:ok, second} = CollectionExports.generate(c)
      assert Map.keys(S3Stub.objects(bucket)) |> length() == 2

      touch_page(item, "third")
      {:ok, third} = CollectionExports.generate(c)

      assert S3Stub.objects(bucket) |> Map.keys() |> Enum.sort() ==
               Enum.sort(["exports/" <> second.gz.key, "exports/" <> third.gz.key])

      assert [%{method: "PUT"}, %{method: "PUT"}, %{method: "PUT"}, delete] =
               S3Stub.requests(bucket)

      assert delete.method == "DELETE"
      assert delete.path == "/downloads/exports/" <> first.gz.key
    end

    test "unchanged records upload nothing", %{collection: c, bucket: bucket} do
      {:ok, export} = CollectionExports.generate(c)
      assert {:unchanged, ^export} = CollectionExports.generate(c)
      assert length(S3Stub.requests(bucket)) == 1
    end

    test "a failed upload raises (the job retries) and records nothing", %{
      collection: c,
      dir: dir
    } do
      S3Stub.start(fail: %{"PUT" => 503})

      assert_raise RuntimeError, ~r/storing export collection-.* failed: {:status, 503}/, fn ->
        CollectionExports.generate(c)
      end

      assert Repo.reload!(c).export == nil
      assert File.ls!(dir) == []
    end

    test "a failed delete of an old generation is logged, not fatal", %{
      collection: c,
      item: item
    } do
      S3Stub.start(fail: %{"DELETE" => 500})
      {:ok, _} = CollectionExports.generate(c)
      touch_page(item, "second")
      {:ok, _} = CollectionExports.generate(c)
      touch_page(item, "third")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, _} = CollectionExports.generate(c)
        end)

      assert log =~ "deleting export collection-#{c.id}-"
    end

    test "a generation recorded meanwhile (another machine) wins; this one is deleted", %{
      collection: c
    } do
      theirs = %{
        "jsonl" => %{"bytes" => 1, "sha256" => "a"},
        "gz" => %{"key" => "collection-#{c.id}-theirs.jsonl.gz", "bytes" => 1, "sha256" => "b"},
        "generated_at" => "2030-01-01T00:00:00"
      }

      bucket =
        S3Stub.start(on_put: fn -> Repo.update_all(Collection, set: [export: theirs]) end)

      assert CollectionExports.generate(c) == :superseded
      assert Repo.reload!(c).export["gz"]["key"] == "collection-#{c.id}-theirs.jsonl.gz"

      assert [%{method: "PUT", path: put}, %{method: "DELETE", path: delete}] =
               S3Stub.requests(bucket)

      assert put == delete
      assert S3Stub.objects(bucket) == %{}
    end
  end

  describe "scheduling" do
    test "a changed item schedules its collections' exports, debounced", %{
      collection: c,
      item: item
    } do
      before = DateTime.utc_now()
      CollectionExports.item_changed(item.id)
      CollectionExports.item_changed(item.id)
      CollectionExports.item_changed("other-item")

      assert [job] = all_enqueued(worker: ExportCollection)
      assert job.args == %{"collection_id" => c.id}
      assert job.state == "scheduled"
      assert DateTime.diff(job.scheduled_at, before) in 595..605

      # an item in no collection schedules nothing
      CollectionExports.item_changed("loose-item")
      assert length(all_enqueued(worker: ExportCollection)) == 1
    end

    test "page changes reach it through refresh_item_status/1", %{collection: c, item: item} do
      Library.refresh_item_status(item.id)
      assert_enqueued(worker: ExportCollection, args: %{collection_id: c.id})
    end

    test "request_now/1 pulls a waiting debounced job forward", %{collection: c, item: item} do
      CollectionExports.item_changed(item.id)
      {:ok, _} = CollectionExports.request_now(c.id)

      assert [job] = all_enqueued(worker: ExportCollection)
      assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) != :gt
    end

    test "scheduling errors never reach the page-submission path" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert CollectionExports.item_changed(:not_an_id) == :ok
        end)

      assert log =~ "collection export scheduling"
    end
  end

  describe "the job" do
    test "a superseded generation is still done", %{collection: c} do
      theirs = %{"gz" => %{"key" => "elsewhere"}}
      S3Stub.start(on_put: fn -> Repo.update_all(Collection, set: [export: theirs]) end)
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})
    end

    test "generates; unknown collections are cancelled", %{collection: c} do
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})
      assert {:ok, _} = CollectionExports.current(c.id)
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})

      assert {:cancel, :collection_not_found} =
               perform_job(ExportCollection, %{collection_id: -1})

      assert ExportCollection.timeout(%Oban.Job{}) == :timer.minutes(30)
    end
  end
end
