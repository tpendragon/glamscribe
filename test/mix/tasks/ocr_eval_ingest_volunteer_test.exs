defmodule Mix.Tasks.Ocr.EvalIngestVolunteerTest do
  # global Req stub and app env
  use GlamScribe.DataCase, async: false
  use GlamScribe.HTTPStub
  use Oban.Testing, repo: GlamScribe.Repo

  import GlamScribe.TaskHelpers
  alias Mix.Tasks.Ocr.{Eval, FetchModels, Ingest, Volunteer}
  alias GlamScribe.DigitalCollectionsStub
  alias GlamScribe.Evals.Run
  alias GlamScribe.Library.{Item, Page}

  @moduletag :capture_log

  setup do
    capture_shell()
    :ok
  end

  describe "Mix.Ocr.Boot" do
    test "accepts fresh and already-running services" do
      assert Mix.Ocr.Boot.ensure_started({:ok, self()}) == :ok
      assert Mix.Ocr.Boot.ensure_started({:error, {:already_started, self()}}) == :ok
    end
  end

  describe "ocr.eval" do
    setup do
      t_page_pipeline()

      eval_set([
        %{id: "en_a", category: "en_print", gt: "Hello page."},
        %{id: "ru_a", category: "ru_print", gt: "Привет"}
      ])

      stub_ocr("Hello page.")
      :ok
    end

    test "--enqueue queues an eval job and exits" do
      assert catch_exit(
               Eval.run(~w(t-page --enqueue --only en,ru --no-layout --notes hi --priority 2))
             ) == :normal

      assert_enqueued(
        worker: GlamScribe.Workers.RunEval,
        args: %{pipeline: "t-page", notes: "hi", layout: false, categories: ["en", "ru"]},
        priority: 2
      )

      assert [{:info, "queued eval job " <> _}] = shell_output()
    end

    test "runs the eval here and prints per-page metrics and a summary" do
      Eval.run(~w(t-page --only en --concurrency 1 --notes cli))

      [run] = Repo.all(Run)
      assert run.notes == "cli"
      out = shell_text()
      assert out =~ "run #{run.id} pipeline=t-page"
      assert out =~ ~r/en_a\s+cer= 0.000/
      refute out =~ "ru_a"
      assert out =~ "summary: {"
      assert out =~ "  en_print: {"
    end

    test "every category by default" do
      Eval.run(~w(t-page))
      out = shell_text()
      assert out =~ "en_a"
      assert out =~ "ru_a"
    end
  end

  describe "ocr.ingest" do
    setup do
      DigitalCollectionsStub.install(missing: ["bbbbbbbb-0000-4000-8000-000000000009"])
      [id | _] = DigitalCollectionsStub.ids()
      %{id: id}
    end

    test "offers the pages to volunteers by default", %{id: id} do
      Ingest.run([id, "--pages", "0", "--replication", "2"])
      assert [{:info, "offered " <> msg}] = shell_output()
      assert msg =~ "of #{id}"
      assert Repo.get!(Item, id)

      assert %{status: "offered", replication: 2} =
               Repo.get_by!(Page, item_id: id, canvas_index: 0)
    end

    test "without --pages every page is offered, read once", %{id: id} do
      Ingest.run([id, "--pipeline", "t-page"])
      assert [{:info, "offered " <> _}] = shell_output()
      item = Repo.get!(Item, id)
      assert item.pipeline == "t-page"
      pages = Repo.all(from p in Page, where: p.item_id == ^id)
      assert length(pages) == item.page_count
      assert Enum.all?(pages, &(&1.status == "offered" and &1.replication == 1))
    end

    test "reports items that can't be ingested" do
      Ingest.run(["bbbbbbbb-0000-4000-8000-000000000009"])
      assert [{:error, "failed bbbbbbbb-0000-4000-8000-000000000009: " <> _}] = shell_output()
    end
  end

  describe "ocr.volunteer" do
    @argv ~w(--server http://coord.invalid --token t --pipelines t-page --once)

    test "reports a failed layout download, then works until there's no work" do
      put_env(
        :layout_onnx,
        Path.join(System.tmp_dir!(), "nope_#{System.unique_integer()}/l.onnx")
      )

      GlamScribe.HTTPStub.stub(fn conn ->
        case conn.request_path do
          "/tpendragon/ocr-runner-page-models/" <> _ -> Plug.Conn.send_resp(conn, 404, "")
          "/api/v1/leases" -> Plug.Conn.send_resp(conn, 204, "")
        end
      end)

      Volunteer.run(@argv)

      assert [
               {:error, "could not fetch the layout model: {:layout_model, 404}"},
               {:info, "done: 0 page(s)"}
             ] = shell_output()
    end

    test "a refused lease fails the task" do
      layout = Path.join(System.tmp_dir!(), "layout_#{System.unique_integer([:positive])}.onnx")
      File.write!(layout, "x")
      on_exit(fn -> File.rm(layout) end)
      put_env(:layout_onnx, layout)
      GlamScribe.HTTPStub.stub(&Plug.Conn.send_resp(&1, 403, "no"))

      assert_raise Mix.Error, ~r/volunteer failed: {:lease, 403/, fn -> Volunteer.run(@argv) end
    end

    test "parse_args/1" do
      System.put_env("OCR_VOLUNTEER_TOKEN", "from-env")
      on_exit(fn -> System.delete_env("OCR_VOLUNTEER_TOKEN") end)

      assert Volunteer.parse_args(~w(--server s --item i --max 3)) == [
               server: "s",
               token: "from-env",
               pipelines: nil,
               item_id: "i",
               max_pages: 3,
               once: false,
               institutions: []
             ]

      # --institution is repeatable
      assert Volunteer.parse_args(
               ~w(--server s --token t --institution princeton.edu --institution yale.edu)
             )[:institutions] == ["princeton.edu", "yale.edu"]

      System.delete_env("OCR_VOLUNTEER_TOKEN")
      assert_raise Mix.Error, ~r/--server and --token/, fn -> Volunteer.parse_args([]) end
      assert_raise Mix.Error, ~r/unknown or invalid/, fn -> Volunteer.parse_args(~w(--bogus)) end
    end
  end

  describe "ocr.fetch_models" do
    # --root sets :weights_root
    setup do: GlamScribe.TestEnv.delete_env(:weights_root)

    test "--list prints the matching manifest entries" do
      FetchModels.run(~w(page-models --list))
      out = shell_text()
      assert out =~ "page-models\tlabels.json\t0 MB"
      assert out =~ "router_uint8.onnx"
    end

    # the page models are in the tree (CI fetches them before the tests)
    test "verifies files that are already present" do
      FetchModels.run(~w(page-models))
      assert [{:info, "all 6 file(s) verified"}] = shell_output()
    end

    test "a failed download fails the task" do
      root = Path.join(System.tmp_dir!(), "weights_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      GlamScribe.HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, ""))

      assert_raise Mix.Error, ~r/failed: .*\{:http, 404\}/, fn ->
        FetchModels.run(~w(page-models --root #{root}))
      end
    end
  end
end
