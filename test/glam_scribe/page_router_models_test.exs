defmodule GlamScribe.PageRouterModelsTest do
  @moduledoc """
  `PageRouter.raw_page/1` over stubbed IIIF: the in-process page and script
  models (real ONNX files) and a fake layout detector.
  """
  use ExUnit.Case, async: true
  use GlamScribe.HTTPStub

  alias GlamScribe.{FakeLayout, HTTPStub, PageRouter, RawClassification}

  @svc "https://iiif.invalid/iiif/2/page"
  @page %{image_service: @svc, width: 1200, height: 1600}

  # a white page with dark bars, as a real JPEG the models can decode
  @jpeg (fn ->
           {w, h} = {120, 160}

           data =
             for y <- 0..(h - 1), _x <- 0..(w - 1), into: <<>> do
               if rem(div(y, 8), 3) == 1, do: <<20, 20, 20>>, else: <<250, 250, 250>>
             end

           StbImage.new(data, {h, w, 3}) |> StbImage.to_binary(:jpg)
         end).()

  setup do
    FakeLayout.put(FakeLayout.result([%{bbox: [10, 10, 500, 200], label: "text"}], 1200, 1600))
  end

  # opts: :image_512 / :image_1600 (body or status)
  defp stub(opts \\ []) do
    test_pid = self()

    HTTPStub.stub(fn conn ->
      cond do
        # a refused size makes the worker ask what the server offers
        # (GlamScribe.IIIFImage): these servers don't say
        String.ends_with?(conn.request_path, "/info.json") ->
          Plug.Conn.send_resp(conn, 404, "")

        String.ends_with?(conn.request_path, "/default.jpg") ->
          send(test_pid, {:image, conn.request_path})
          size = if conn.request_path =~ "!512,512", do: 512, else: 1600

          case Keyword.get(opts, :"image_#{size}", @jpeg) do
            status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
            body -> Plug.Conn.send_resp(conn, 200, body)
          end
      end
    end)
  end

  describe "raw_page/1" do
    test "collects the page, script and layout model outputs" do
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

    test "a page smaller than 1600 px is asked for at its own size, not upscaled" do
      # TAMU refuses (403) to make an image bigger than it is
      stub()
      assert {:ok, _} = PageRouter.raw_page(%{@page | width: 261, height: 868})
      assert_received {:image, "/iiif/2/page/full/!512,512/0/default.jpg"}
      assert_received {:image, "/iiif/2/page/full/!868,868/0/default.jpg"}
    end

    test "the coordinator decides a pipeline from the raw outputs" do
      stub()
      assert {:ok, raw} = PageRouter.raw_page(@page)
      assert {:ok, c} = RawClassification.classify(raw)

      for profile <- [:volunteer, :accurate] do
        assert %{pipeline: p, reason: _, rotate: r} = PageRouter.decide(c, nil, profile)
        assert is_binary(p) and r in [0, 90, 180, 270]
      end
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
    end
  end
end
