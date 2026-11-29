defmodule OcrRunner.LayoutTest do
  use ExUnit.Case, async: false

  alias OcrRunner.Layout

  setup do
    prev =
      {Application.get_env(:ocr_runner, :layout_backend),
       Application.get_env(:ocr_runner, :layout_onnx)}

    on_exit(fn ->
      {backend, onnx} = prev
      restore(:layout_backend, backend)
      restore(:layout_onnx, onnx)
    end)
  end

  defp restore(key, nil), do: Application.delete_env(:ocr_runner, key)
  defp restore(key, value), do: Application.put_env(:ocr_runner, key, value)

  describe "backend/0" do
    test "uses the configured backend" do
      Application.put_env(:ocr_runner, :layout_backend, :http)
      assert Layout.backend() == :http
      Application.put_env(:ocr_runner, :layout_backend, :ortex)
      assert Layout.backend() == :ortex
    end

    test "unset, picks :ortex only when the ONNX file exists" do
      Application.delete_env(:ocr_runner, :layout_backend)
      Application.put_env(:ocr_runner, :layout_onnx, "/nonexistent/pp_doclayout_v3.onnx")
      assert Layout.backend() == :http

      Application.put_env(:ocr_runner, :layout_onnx, __ENV__.file)
      assert Layout.backend() == :ortex
    end
  end

  test "the :ortex backend runs in-process (no HTTP call)" do
    Application.put_env(:ocr_runner, :layout_backend, :ortex)
    # undecodable input fails in OcrRunner.LayoutModel before any model or network use
    assert {:error, _} = Layout.detect("not an image", direction: "ltr")
  end

  describe "the :http backend" do
    setup do
      OcrRunner.HTTPStub.install()
      Application.put_env(:ocr_runner, :layout_backend, :http)
      :ok
    end

    test "regions without an order keep the service's order" do
      OcrRunner.HTTPStub.stub(fn conn ->
        Req.Test.json(conn, %{
          "width" => 10,
          "height" => 20,
          "model" => "pp",
          "elapsed_ms" => 1,
          "regions" => [
            %{"bbox" => [0, 0, 1, 1], "label" => "title", "score" => 0.9, "order" => 5},
            %{"bbox" => [0, 5, 1, 6], "label" => "text", "score" => 0.5}
          ]
        })
      end)

      # the unordered region takes its position (1) as its order
      assert {:ok, %{width: 10, regions: [%{label: "text", order: 1}, %{order: 5}]}} =
               Layout.detect("img")
    end

    test "transport errors are returned" do
      Req.default_options(plug: {Req.Test, OcrRunner.HTTPStub}, max_retries: 0)
      OcrRunner.HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))
      assert {:error, %Req.TransportError{reason: :econnrefused}} = Layout.detect("img")
    end
  end
end
