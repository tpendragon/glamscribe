defmodule OcrRunner.CollectionExportsTest do
  # app env (the exports dir): not async
  use OcrRunner.DataCase, async: false
  use Oban.Testing, repo: OcrRunner.Repo

  import OcrRunner.DatasetFixtures

  alias OcrRunner.{CollectionExports, JSONSchema, Library}
  alias OcrRunner.Library.{Collection, CollectionItem, Page}
  alias OcrRunner.Workers.ExportCollection

  @schema "../../priv/static/schema/ocr_runner.page.v2.json"
          |> Path.expand(__DIR__)
          |> File.read!()
          |> Jason.decode!()

  setup do
    dir = Path.join(System.tmp_dir!(), "ocr_runner_exports_#{System.unique_integer([:positive])}")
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

  defp put_env(key, value) do
    prev = Application.fetch_env(:ocr_runner, key)
    Application.put_env(:ocr_runner, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:ocr_runner, key, v)
        :error -> Application.delete_env(:ocr_runner, key)
      end
    end)
  end

  defp sha(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp touch_page(item, text) do
    Repo.get_by!(Page, item_id: item.id, canvas_index: 1)
    |> Ecto.Changeset.change(
      text: text,
      updated_at: NaiveDateTime.add(~N[2030-01-01 00:00:00], System.unique_integer([:positive]))
    )
    |> Repo.update!()
  end

  describe "generate/2" do
    test "writes the records as JSON Lines and gzip, with metadata", %{collection: c, item: item} do
      assert CollectionExports.current(c) == :none
      assert {:ok, export} = CollectionExports.generate(c)

      body = File.read!(export.jsonl.path)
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

      gz = File.read!(export.gz.path)
      assert :zlib.gunzip(gz) == body
      assert export.gz.bytes == byte_size(gz)
      assert export.gz.sha256 == sha(gz)

      assert CollectionExports.current(c.id) == {:ok, export}
    end

    test "small batches give the same file", %{collection: c} do
      {:ok, big} = CollectionExports.generate(c)
      put_env(CollectionExports, batch_size: 1)
      {:ok, small} = CollectionExports.generate(c, force: true)
      assert small.jsonl.sha256 == big.jsonl.sha256
      assert small.jsonl.path != big.jsonl.path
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
      assert File.exists?(first.jsonl.path)

      touch_page(item, "third")
      {:ok, third} = CollectionExports.generate(c)
      refute File.exists?(first.jsonl.path)
      refute File.exists?(first.gz.path)
      assert File.exists?(second.jsonl.path)

      files = dir |> File.ls!() |> Enum.sort()
      assert length(files) == 5
      assert "collection-#{c.id}.json" in files
      assert Path.basename(third.gz.path) in files
    end

    test "missing files or broken metadata count as no export", %{collection: c, dir: dir} do
      {:ok, export} = CollectionExports.generate(c)
      File.rm!(export.gz.path)
      assert CollectionExports.current(c) == :none

      {:ok, _} = CollectionExports.generate(c)
      File.write!(Path.join(dir, "collection-#{c.id}.json"), ~s({"jsonl": 1}))
      assert CollectionExports.current(c) == :none

      File.write!(
        Path.join(dir, "collection-#{c.id}.json"),
        ~s({"jsonl": {}, "gz": {}, "generated_at": "yesterday"})
      )

      assert CollectionExports.current(c) == :none
    end

    test "the default directory is under tmp" do
      Application.delete_env(:ocr_runner, :collection_exports_dir)
      assert CollectionExports.dir() == Path.join(System.tmp_dir!(), "ocr_runner_exports")
    end

    test "a failed generation leaves no temporary files", %{collection: c, dir: dir} do
      File.mkdir_p!(dir)
      # the metadata path is a directory: the final rename fails
      File.mkdir_p!(Path.join(dir, "collection-#{c.id}.json"))
      File.write!(Path.join([dir, "collection-#{c.id}.json", "x"]), "")
      assert_raise File.RenameError, fn -> CollectionExports.generate(c) end
      refute dir |> File.ls!() |> Enum.any?(&String.ends_with?(&1, ".jsonl.tmp"))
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
    test "generates; unknown collections are cancelled", %{collection: c} do
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})
      assert {:ok, _} = CollectionExports.current(c)
      assert :ok = perform_job(ExportCollection, %{collection_id: c.id})

      assert {:cancel, :collection_not_found} =
               perform_job(ExportCollection, %{collection_id: -1})

      assert ExportCollection.timeout(%Oban.Job{}) == :timer.minutes(30)
    end
  end
end
