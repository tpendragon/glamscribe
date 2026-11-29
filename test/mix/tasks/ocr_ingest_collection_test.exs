defmodule Mix.Tasks.Ocr.IngestCollectionTest do
  use OcrRunner.DataCase, async: false
  use OcrRunner.HTTPStub
  use Oban.Testing, repo: OcrRunner.Repo

  alias Mix.Tasks.Ocr.IngestCollection, as: Task
  alias OcrRunner.{Collections, Library}
  alias OcrRunner.DigitalCollectionsStub, as: Stub
  alias OcrRunner.Workers.IngestCollection

  @moduletag :capture_log

  setup do
    Stub.install()
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    prev = Application.get_env(:ocr_runner, OcrRunner.DigitalCollections)

    Application.put_env(
      :ocr_runner,
      OcrRunner.DigitalCollections,
      Keyword.put(prev || [], :per_page, 2)
    )

    on_exit(fn -> Application.put_env(:ocr_runner, OcrRunner.DigitalCollections, prev) end)
    :ok
  end

  defp output do
    receive do
      {:mix_shell, _kind, [msg]} -> [msg | output()]
    after
      0 -> []
    end
  end

  describe "parse_args/1" do
    test "one input plus flags" do
      assert Task.parse_args(["slug", "--enqueue"]) == {[enqueue: true], "slug"}
      assert Task.parse_args(["--preview", "slug"]) == {[preview: true], "slug"}
    end

    test "usage errors" do
      assert_raise Mix.Error, ~r/usage/, fn -> Task.parse_args([]) end
      assert_raise Mix.Error, ~r/usage/, fn -> Task.parse_args(["a", "b"]) end
      assert_raise Mix.Error, ~r/invalid option/, fn -> Task.parse_args(["a", "--bogus"]) end
    end

    test "documents its flags" do
      doc = Elixir.Mix.Task.shortdoc(Task)
      for flag <- ~w(--enqueue --preview), do: assert(doc =~ flag)
    end
  end

  test "ingests the whole collection in this process" do
    Task.run(["https://digital-collections.princeton.edu/collections/ethiopic_manuscripts"])

    out = output()

    assert Enum.any?(
             out,
             &(&1 =~ ~s|ingesting ethiopic_manuscripts "Ethiopic Manuscripts & Scrolls" (5 items)|)
           )

    assert Enum.any?(out, &(&1 =~ "5/5: 4 new, 1 already present, 0 failed"))
    assert List.last(out) == "done: ethiopic_manuscripts"

    c = Collections.get_by_slug("ethiopic_manuscripts")
    assert c.status == "done"
    assert Library.collection_item_ids(c.id) == Stub.ids()
    # no job: the work was done here
    refute_enqueued(worker: IngestCollection)
  end

  test "runs in chunks when the collection is longer than a job's share" do
    prev = Application.get_env(:ocr_runner, OcrRunner.Collections)
    Application.put_env(:ocr_runner, OcrRunner.Collections, Keyword.put(prev, :pages_per_job, 1))
    on_exit(fn -> Application.put_env(:ocr_runner, OcrRunner.Collections, prev) end)

    Task.run(["ethiopic_manuscripts"])
    out = output()
    assert Enum.any?(out, &(&1 =~ "2/5: 2 new"))
    assert List.last(out) == "done: ethiopic_manuscripts"
  end

  test "--enqueue leaves the work to the :collections queue" do
    Task.run(["ethiopic_manuscripts", "--enqueue"])

    c = Collections.get_by_slug("ethiopic_manuscripts")
    assert c.status == "queued"
    assert_enqueued(worker: IngestCollection, args: %{collection_id: c.id})
    assert [msg] = output()
    assert msg =~ "queued collection ethiopic_manuscripts"
  end

  test "--preview only prints the title and count" do
    Task.run(["ethiopic_manuscripts", "--preview"])
    assert output() == ["Ethiopic Manuscripts & Scrolls (ethiopic_manuscripts): 5 items"]
    assert Collections.count() == 0
  end

  test "failures exit non-zero with a message" do
    for args <- [["nope"], ["nope", "--enqueue"], ["nope", "--preview"]] do
      assert catch_exit(Task.run(args)) == {:shutdown, 1}
      assert output() == ["failed nope: collection not found"]
    end

    Stub.install(search: fn page -> if page == 2, do: {500, "oops"} end)
    assert catch_exit(Task.run(["ethiopic_manuscripts"])) == {:shutdown, 1}
    assert List.last(output()) == "failed ethiopic_manuscripts: HTTP 500"
    assert Collections.get_by_slug("ethiopic_manuscripts").next_page == 2
  end
end
