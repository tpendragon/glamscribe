defmodule GlamScribe.InstitutionDataTest do
  @moduledoc "An institution's data: its public page's queries and its bulk download."
  # app env (the exports dir): not async
  use GlamScribe.DataCase, async: false
  use Oban.Testing, repo: GlamScribe.Repo

  alias GlamScribe.{CollectionExports, Institutions, Library}
  alias GlamScribe.Library.{Institution, Item, Page}
  alias GlamScribe.Workers.ExportCollection

  setup do
    dir = Path.join(System.tmp_dir!(), "glam_scribe_inst_#{System.unique_integer([:positive])}")
    GlamScribe.TestEnv.put_env(:collection_exports_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)

    inst = institution!("example.edu", "Example Library")
    other = institution!("elsewhere.org", "Elsewhere")

    book = item!(inst, "book", "A Book", done: 2, waiting: 1)
    item!(inst, "letters", "Letters 100%", waiting: 2)
    item!(inst, "gold-holder", "Gold", done: 1, status: "gold")
    item!(other, "theirs", "Theirs", done: 1)

    %{inst: inst, other: other, book: book}
  end

  defp institution!(domain, name, status \\ "approved"),
    do: Repo.insert!(%Institution{domain: domain, name: name, status: status})

  defp item!(inst, id, label, opts) do
    done = Keyword.get(opts, :done, 0)
    waiting = Keyword.get(opts, :waiting, 0)
    url = "https://iiif.#{inst.domain}/#{id}/manifest"

    item =
      Repo.insert!(%Item{
        id: id,
        label: label,
        manifest_url: url,
        institution_id: inst.id,
        status: Keyword.get(opts, :status, "processing"),
        page_count: done + waiting
      })

    for n <- 0..(done + waiting - 1)//1 do
      Repo.insert!(%Page{
        item_id: id,
        canvas_index: n,
        canvas_id: "#{url}/canvas/#{n}",
        status: if(n < done, do: "done", else: "offered"),
        text: if(n < done, do: "page #{n} of #{label}")
      })
    end

    item
  end

  describe "queries" do
    test "only approved institutions are public, by domain in any case", %{inst: inst} do
      assert Institutions.get_public("EXAMPLE.edu").id == inst.id
      institution!("waiting.org", "Waiting", "pending")
      assert Institutions.get_public("waiting.org") == nil
      assert Institutions.get_public(nil) == nil
    end

    test "its items, not hidden gold holders or anyone else's", %{inst: inst} do
      assert Institutions.item_ids(inst.id) == ["book", "letters"]

      assert Institutions.totals(inst.id) == %{
               items: 2,
               items_with_text: 1,
               pages: 5,
               pages_done: 2
             }
    end

    test "items: read ones first, searchable by title or manifest, a page at a time", %{
      inst: inst
    } do
      assert Enum.map(Institutions.items(inst.id), & &1.id) == ["book", "letters"]
      assert [%{id: "letters", pages_done: 0}] = Institutions.items(inst.id, 1, "  lett ")
      assert [%{id: "book"}] = Institutions.items(inst.id, 1, "book/manifest")
      # % and _ are literal
      assert [%{id: "letters"}] = Institutions.items(inst.id, 1, "100%")
      assert Institutions.items(inst.id, 1, "_") == []

      for n <- 1..Institutions.per_page(), do: item!(inst, "more-#{n}", "More #{n}", waiting: 1)
      assert length(Institutions.items(inst.id, 1)) == Institutions.per_page()
      assert [_, _] = Institutions.items(inst.id, 2)
      # a page before the first is the first
      assert Institutions.items(inst.id, 0) == Institutions.items(inst.id, 1)
    end

    test "an example canvas: the item asked for, else the first with text", %{
      inst: inst,
      other: other
    } do
      assert %{item_id: "book", canvas_id: "https://iiif.example.edu/book/manifest/canvas/0"} =
               Institutions.example_canvas(inst.id)

      assert Institutions.example_canvas(inst.id, "letters") == nil
      # not one of its items
      assert Institutions.example_canvas(inst.id, "theirs") == nil
      assert %{item_id: "theirs"} = Institutions.example_canvas(other.id, "theirs")
    end

    test "the index: approved institutions with items, by name", %{inst: inst, other: other} do
      institution!("empty.org", "Empty")
      institution!("waiting.org", "Waiting", "pending")

      # "Elsewhere" before "Example Library"
      assert [
               %{institution: %{id: first}, items: 1, pages_done: 1},
               %{institution: %{id: second}, items: 2, pages_done: 2}
             ] = Institutions.list_public()

      assert {first, second} == {other.id, inst.id}
    end
  end

  describe "its bulk download" do
    test "every finished page of its items, and only its", %{inst: inst} do
      assert {:ok, export} = CollectionExports.generate(inst)
      assert export.records == 2 and export.items == 2

      lines = export.gz.path |> File.read!() |> :zlib.gunzip() |> String.split("\n", trim: true)
      assert length(lines) == 2
      assert Enum.all?(lines, &(Jason.decode!(&1)["text"] =~ "A Book"))
      assert Path.basename(export.gz.path) =~ ~r/^institution-#{inst.id}-/

      meta = Path.join(CollectionExports.dir(), "institution-#{inst.id}.json")

      assert %{"domain" => "example.edu", "institution_id" => _} =
               meta |> File.read!() |> Jason.decode!()

      assert {:unchanged, _} = CollectionExports.generate(inst)
      assert CollectionExports.current({:institution, inst.id}) == CollectionExports.current(inst)

      # it says which machine has it
      assert Repo.reload!(inst).export_node == Atom.to_string(node())
    end

    test "a changed item schedules its institution's download, debounced", %{inst: inst} do
      Library.refresh_item_status("book")

      assert [job] = all_enqueued(worker: ExportCollection)
      assert job.args == %{"institution_id" => inst.id}

      # an item with no institution schedules nothing more
      Repo.insert!(%Item{id: "loose", label: "Loose", manifest_url: "https://x.example/m"})
      CollectionExports.item_changed("loose")
      assert length(all_enqueued(worker: ExportCollection)) == 1
    end

    test "the job generates it; an unknown institution is cancelled", %{inst: inst} do
      assert :ok = perform_job(ExportCollection, %{institution_id: inst.id})
      assert {:ok, %{records: 2}} = CollectionExports.current(inst)

      assert {:cancel, :institution_not_found} =
               perform_job(ExportCollection, %{institution_id: -1})
    end
  end
end
