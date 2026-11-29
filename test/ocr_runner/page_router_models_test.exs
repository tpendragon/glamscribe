defmodule OcrRunner.PageRouterModelsTest do
  @moduledoc """
  `PageRouter.route/2`, `classify_page/1` and `raw_page/1` over stubbed IIIF
  and model-server HTTP: the in-process page and script models (real ONNX
  files) for `:ortex`, the model server's `/route` for `:http`.
  """
  use ExUnit.Case, async: false
  use OcrRunner.HTTPStub

  alias OcrRunner.{HTTPStub, PageRouter}

  @svc "https://iiif.invalid/iiif/2/page"
  @page %{image_service: @svc, width: 600, height: 800}

  # a white page with dark bars, as a real JPEG the models can decode
  @jpeg (fn ->
           {w, h} = {120, 160}

           data =
             for y <- 0..(h - 1), _x <- 0..(w - 1), into: <<>> do
               if rem(div(y, 8), 3) == 1, do: <<20, 20, 20>>, else: <<250, 250, 250>>
             end

           StbImage.new(data, {h, w, 3}) |> StbImage.to_binary(:jpg)
         end).()

  @layout %{
    "width" => 1200,
    "height" => 1600,
    "model" => "stub-layout",
    "elapsed_ms" => 1,
    "regions" => [%{"bbox" => [10, 10, 500, 200], "label" => "text", "score" => 0.9}]
  }

  @http_classification %{
    "scripts" => ["latin"],
    "material" => "printed",
    "layout" => "simple",
    "has_text" => true,
    "rotate" => 0
  }

  setup do
    prev = Application.get_env(:ocr_runner, :router_backend)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ocr_runner, :router_backend, prev),
        else: Application.delete_env(:ocr_runner, :router_backend)
    end)

    :ok
  end

  # opts: :image (body or status per size), :route (status or body)
  defp stub(opts \\ []) do
    test_pid = self()

    HTTPStub.stub(fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/default.jpg") ->
          send(test_pid, {:image, conn.request_path})
          size = if conn.request_path =~ "!512,512", do: 512, else: 1600

          case Keyword.get(opts, :"image_#{size}", @jpeg) do
            status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
            body -> Plug.Conn.send_resp(conn, 200, body)
          end

        conn.request_path == "/layout" ->
          Req.Test.json(conn, @layout)

        conn.request_path == "/route" ->
          case Keyword.get(opts, :route, @http_classification) do
            status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "nope")
            body -> Req.Test.json(conn, body)
          end
      end
    end)
  end

  describe ":ortex (in-process models)" do
    setup do
      Application.put_env(:ocr_runner, :router_backend, :ortex)
      :ok
    end

    test "classify/1 runs the page classifier" do
      assert {:ok, %{"material" => _, "scripts" => _, "elapsed_ms" => _}} =
               PageRouter.classify(@jpeg)
    end

    test "raw_page/1 collects the page, script and layout model outputs" do
      stub()
      assert {:ok, raw} = PageRouter.raw_page(@page)
      assert raw["v"] == 1
      refute Map.has_key?(raw["page"], "elapsed_ms")
      assert %{"script" => _, "orientation" => _} = raw["script"]
      refute Map.has_key?(raw["script"], "elapsed_ms")
      assert %{"width" => 1200, "regions" => [%{"label" => "text"}]} = raw["layout"]
      assert_received {:image, "/iiif/2/page/full/!512,512/0/default.jpg"}
      assert_received {:image, "/iiif/2/page/full/!1600,1600/0/default.jpg"}
    end

    test "route/2 decides a pipeline from the models' outputs" do
      stub()
      assert {:ok, %{pipeline: p, reason: _, rotate: r}} = PageRouter.route(@page)
      assert is_binary(p) and r in [0, 90, 180, 270]
      assert {:ok, %{pipeline: _}} = PageRouter.route(@page, :accurate)
    end

    test "without the 1600 px image the page classifier decides alone" do
      stub(image_1600: 404)
      assert {:ok, raw} = PageRouter.raw_page(@page)
      refute Map.has_key?(raw, "script") or Map.has_key?(raw, "layout")
    end

    test "a model that can't read the 1600 px image is left out" do
      stub(image_1600: "not an image")
      assert {:ok, raw} = PageRouter.raw_page(@page)
      refute Map.has_key?(raw, "script")
      assert %{"regions" => [_]} = raw["layout"]
    end

    test "an image fetch failure is returned" do
      stub(image_512: 404)
      assert {:error, {:http, 404, _}} = PageRouter.raw_page(@page)
      assert {:error, {:http, 404, _}} = PageRouter.route(@page)
    end
  end

  describe ":http (the model server's /route)" do
    setup do
      Application.put_env(:ocr_runner, :router_backend, :http)
      :ok
    end

    test "classify/1 posts the image to /route" do
      stub()
      assert {:ok, @http_classification} = PageRouter.classify(@jpeg)
    end

    test "raw_page/1 says the page classifier is remote" do
      assert {:error, :router_on_http} = PageRouter.raw_page(@page)
    end

    test "classify_page/1 refines /route's answer with the local script and layout models" do
      stub()
      assert {:ok, c} = PageRouter.classify_page(@page)
      assert c["material"] == "printed"
      assert Map.has_key?(c, "table_kind")
      assert {:ok, %{pipeline: "nemotron-page"}} = PageRouter.route(@page)
    end

    test "/route errors are returned" do
      stub(route: 400)
      assert {:error, {:route_http, 400, "nope"}} = PageRouter.classify_page(@page)
    end

    test "an image fetch failure is returned" do
      stub(image_512: 404)
      assert {:error, {:http, 404, _}} = PageRouter.classify_page(@page)
    end

    test "transport errors are returned" do
      Req.default_options(plug: {Req.Test, OcrRunner.HTTPStub}, max_retries: 0)
      HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))
      assert {:error, %Req.TransportError{reason: :econnrefused}} = PageRouter.classify("img")
    end
  end
end
