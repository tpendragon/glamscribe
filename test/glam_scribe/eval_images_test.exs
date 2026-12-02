defmodule GlamScribe.EvalImagesTest do
  # sets :eval_dir app env (via eval_set/1) and captures the mix shell
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub

  import GlamScribe.TaskHelpers, only: [eval_set: 1, shell_output: 0]

  alias GlamScribe.Evals

  setup do
    dir =
      eval_set([
        %{id: "en_print__a_001", category: "en_print", gt: "a"},
        %{id: "zh_toc__b_002", category: "zh_toc", gt: "b"}
      ])

    %{dir: dir, images: Path.join(dir, "images")}
  end

  defp serve(test) do
    GlamScribe.HTTPStub.stub(fn conn ->
      send(test, {:get, conn.request_path})
      Plug.Conn.send_resp(conn, 200, "jpeg bytes")
    end)
  end

  test "downloads each missing page image at 2000 px from its IIIF service", %{images: images} do
    serve(self())

    assert %{fetched: 2, present: 0, failed: []} = Evals.fetch_images()
    assert_received {:get, "/iiif/2/en_print__a_001/full/!2000,2000/0/default.jpg"}
    assert_received {:get, "/iiif/2/zh_toc__b_002/full/!2000,2000/0/default.jpg"}
    assert File.read!(Path.join(images, "zh_toc__b_002.jpg")) == "jpeg bytes"

    # already there: skipped, unless forced
    assert %{fetched: 0, present: 2} = Evals.fetch_images()
    refute_received {:get, _}
    assert %{fetched: 2} = Evals.fetch_images(force: true)
  end

  test "only some categories; failures leave no partial file", %{images: images} do
    GlamScribe.HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, "gone"))

    assert %{fetched: 0, failed: [{"zh_toc__b_002", {:http, 404}}]} =
             Evals.fetch_images(only: ["zh_"])

    refute File.exists?(Path.join(images, "zh_toc__b_002.jpg"))
    refute File.exists?(Path.join(images, "zh_toc__b_002.jpg.part"))
    refute File.exists?(Path.join(images, "en_print__a_001.jpg"))

    GlamScribe.HTTPStub.stub(&Req.Test.transport_error(&1, :closed))

    assert %{failed: [{_, %Req.TransportError{reason: :closed}}]} =
             Evals.fetch_images(only: ["zh_"])
  end

  test "mix ocr.evals.fetch_images reports what it did" do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    GlamScribe.HTTPStub.stub(fn conn ->
      if conn.request_path =~ "zh_toc",
        do: Plug.Conn.send_resp(conn, 500, ""),
        else: Plug.Conn.send_resp(conn, 200, "x")
    end)

    Mix.Tasks.Ocr.Evals.FetchImages.run(~w(--only en_,zh_ --force))

    assert [
             {:error, "could not fetch zh_toc__b_002: {:http, 500}"},
             {:info, "eval images: 1 downloaded, 0 already present, 1 failed"}
           ] = shell_output()

    # some pages by id
    Mix.Tasks.Ocr.Evals.FetchImages.run(~w(--ids en_print__a_001 --force))
    assert [{:info, "eval images: 1 downloaded, 0 already present, 0 failed"}] = shell_output()
  end
end
