defmodule OcrRunner.PathsTest do
  # some tests set the :data_root app env
  use ExUnit.Case, async: false

  alias OcrRunner.{Evals, LayoutModel, Paths, ScriptModel}

  @source Path.expand("../..", __DIR__)

  defp with_data_root(value) do
    prev = Application.fetch_env(:ocr_runner, :data_root)
    Application.put_env(:ocr_runner, :data_root, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:ocr_runner, :data_root, v)
        :error -> Application.delete_env(:ocr_runner, :data_root)
      end
    end)
  end

  test "dev and test read from the source tree" do
    assert Paths.source_root() == @source
    assert Paths.root() == @source
    assert Paths.path("router/model") == Path.join(@source, "router/model")
  end

  test ":priv resolves inside the built app, wherever it is unpacked" do
    assert Paths.root(:priv) == Application.app_dir(:ocr_runner, "priv/data")
    assert Paths.path("evals", :priv) == Application.app_dir(:ocr_runner, "priv/data/evals")
  end

  test "a directory data root is used as is" do
    assert Paths.root("/srv/ocr") == "/srv/ocr"
    assert Paths.path("router/model", "/srv/ocr") == "/srv/ocr/router/model"
  end

  test "static_from gives Plug.Static an app-relative path for releases" do
    assert Paths.static_from("browser_worker", :priv) ==
             {:ocr_runner, "priv/data/browser_worker"}

    assert Paths.static_from("router/model", :source) == Path.join(@source, "router/model")
    assert Paths.static_from("router/model", "/srv/ocr") == "/srv/ocr/router/model"

    # Plug.Static resolves {app, path} against the app dir at request time
    {app, rel} = Paths.static_from("router/model", :priv)
    assert Path.join(Application.app_dir(app), rel) == Paths.path("router/model", :priv)
  end

  test "the page models and eval set follow the configured data root" do
    with_data_root("/srv/ocr")

    assert ScriptModel.path() == "/srv/ocr/router/model/script_crops.onnx"
    assert LayoutModel.path() == "/srv/ocr/model_server/models/pp_doclayout_v3.onnx"
    assert Evals.eval_dir() == "/srv/ocr/evals"
  end

  test "defaults point at the files the source tree ships" do
    assert ScriptModel.path() == Path.join(@source, "router/model/script_crops.onnx")
    assert LayoutModel.path() == Path.join(@source, "model_server/models/pp_doclayout_v3.onnx")
    assert Evals.eval_dir() == Path.join(@source, "evals")
    assert File.regular?(Path.join(Evals.eval_dir(), "pages.json"))
  end
end
