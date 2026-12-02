defmodule GlamScribe.Volunteer.ClientTest do
  @moduledoc """
  The volunteer client's error paths and loop against a stubbed coordinator
  (`Req.Test`, via `GlamScribe.HTTPStub`, which also stubs IIIF).
  """
  use ExUnit.Case, async: true
  use GlamScribe.HTTPStub

  import ExUnit.CaptureLog
  alias GlamScribe.HTTPStub
  alias GlamScribe.Volunteer.Client

  @unit %{
    "page_id" => 1,
    "image_service" => "https://iiif.invalid/iiif/2/p",
    "width" => 1000,
    "height" => 2000
  }

  @opts [
    server: "http://ocr.test",
    token: "t",
    pipelines: ["lighton4b"],
    req_options: [retry: false]
  ]

  @classification %{
    "scripts" => ["latin"],
    "material" => "printed",
    "layout" => "simple",
    "has_text" => true,
    "rotate" => 0
  }

  # `lease`: what POST /api/v1/leases answers (a unit, a status, :transport,
  # or a list of those, one per call); `post`: what POST /api/v1/leases/1 does
  defp coordinator(lease, post \\ 201) do
    test_pid = self()
    {:ok, leases} = Agent.start_link(fn -> List.wrap(lease) end)
    {:ok, posts} = Agent.start_link(fn -> List.wrap(post) end)

    next = fn agent ->
      Agent.get_and_update(agent, fn
        [last] -> {last, [last]}
        [r | rest] -> {r, rest}
      end)
    end

    HTTPStub.stub(fn conn ->
      case conn.request_path do
        "/api/v1/leases" ->
          respond(conn, next.(leases))

        "/api/v1/leases/1" ->
          {body, conn} = HTTPStub.json_body(conn)
          send(test_pid, {:posted, body})
          respond(conn, next.(posts))

        path ->
          if String.ends_with?(path, "/default.jpg"),
            do: Plug.Conn.send_resp(conn, 200, "JPEG"),
            else: Plug.Conn.send_resp(conn, 599, "unexpected #{path}")
      end
    end)
  end

  defp respond(conn, :transport), do: Req.Test.transport_error(conn, :econnrefused)

  # a 429 with a Retry-After header (nil: without one)
  defp respond(conn, {429, retry_after}) do
    conn =
      if retry_after, do: Plug.Conn.put_resp_header(conn, "retry-after", retry_after), else: conn

    respond(conn, 429)
  end

  defp respond(conn, %{} = unit), do: Req.Test.json(conn, unit)

  defp respond(conn, status) when is_integer(status),
    do: conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"status" => status})

  defp route_unit, do: Map.put(@unit, "task", "route")

  defp ocr_unit(route \\ %{"pipeline" => "lighton4b", "rotate" => 0}),
    do: @unit |> Map.put("task", "ocr") |> Map.put("route", route)

  describe "route units" do
    test "a :classify function: the classification is sent, not raw outputs" do
      coordinator(route_unit())

      assert {:ok, 1} =
               Client.run_once(Keyword.put(@opts, :classify, fn _ -> {:ok, @classification} end))

      assert_received {:posted, %{"task" => "route", "classification" => c}}
      assert c["material"] == "printed" and c["scripts"] == ["latin"]
    end

    test "a routing model failure is a classify error" do
      coordinator(route_unit())

      assert {:error, {:classify, :boom}} =
               Client.run_once(Keyword.put(@opts, :raw_page, fn _ -> {:error, :boom} end))

      refute_received {:posted, _}
    end

    test "a rejected or failed route submission is an error" do
      opts = Keyword.put(@opts, :classify, fn _ -> {:ok, @classification} end)

      coordinator(route_unit(), 409)
      assert {:error, {:route, 409, %{"status" => 409}}} = Client.run_once(opts)

      coordinator(route_unit(), :transport)
      assert {:error, %Req.TransportError{reason: :econnrefused}} = Client.run_once(opts)
    end
  end

  describe "ocr units" do
    test "a unit without a route is refused" do
      coordinator(ocr_unit(nil))
      assert {:error, :unrouted_unit} = Client.run_once(@opts)
    end

    test "a processing failure is reported" do
      coordinator(ocr_unit())
      opts = Keyword.put(@opts, :process_route, fn _, _ -> {:error, :model_down} end)
      assert {:error, {:process, :model_down}} = Client.run_once(opts)
    end

    test "a rejected or failed result submission is an error" do
      ok = fn _, route ->
        {:ok, %{text: "t", regions: [], route: route, elapsed_ms: 1}}
      end

      opts = Keyword.put(@opts, :process_route, ok)

      coordinator(ocr_unit(), 422)
      assert {:error, {:submit, 422, _}} = Client.run_once(opts)

      coordinator(ocr_unit(), :transport)
      assert {:error, %Req.TransportError{}} = Client.run_once(opts)
    end
  end

  test "an institution preference goes in the lease body; none leaves it out" do
    test_pid = self()

    HTTPStub.stub(fn conn ->
      {body, conn} = HTTPStub.json_body(conn)
      send(test_pid, {:lease_body, body})
      Plug.Conn.send_resp(conn, 204, "")
    end)

    assert Client.run_once(@opts ++ [institutions: ["princeton.edu", "yale.edu"]]) == :no_work
    assert_received {:lease_body, %{"institutions" => ["princeton.edu", "yale.edu"]}}

    assert Client.run_once(@opts ++ [institutions: []]) == :no_work
    assert_received {:lease_body, body}
    refute Map.has_key?(body, "institutions")
  end

  test "a lease transport failure is an error" do
    coordinator(:transport)
    assert {:error, %Req.TransportError{}} = Client.run_once(@opts)
  end

  test "page_input/1 ignores expected scripts that aren't a list" do
    assert Client.page_input(Map.put(@unit, "expected_scripts", "latin")).expected_scripts == nil

    assert Client.page_input(Map.put(@unit, "expected_scripts", ["latin"])).expected_scripts == [
             :latin
           ]
  end

  test "run/1 waits out idle and failed leases, then stops at :max_pages" do
    coordinator([204, 500, route_unit()])

    opts =
      @opts
      |> Keyword.put(:classify, fn _ -> {:ok, @classification} end)
      |> Keyword.merge(max_pages: 1, idle_ms: 0)

    log = capture_log(fn -> assert {:ok, 1} = Client.run(opts) end)
    assert log =~ "{:lease, 500"
    assert_received {:posted, %{"task" => "route"}}
  end

  describe "rate limits (429 + Retry-After)" do
    setup do
      test = self()
      %{opts: Keyword.put(@opts, :sleep, &send(test, {:slept, &1}))}
    end

    test "a limited lease says how long to wait", %{opts: opts} do
      coordinator({429, "7"})
      assert Client.run_once(opts) == {:rate_limited, 7}

      # without a usable Retry-After: a minute
      for header <- [nil, "soon"] do
        coordinator({429, header})
        assert Client.run_once(opts) == {:rate_limited, 60}
      end

      coordinator({429, "7"})
      assert Client.run(Keyword.put(opts, :once, true)) == {:error, {:rate_limited, 7}}
    end

    test "run/1 waits it out, then carries on", %{opts: opts} do
      coordinator([{429, "3"}, route_unit()])

      opts =
        opts
        |> Keyword.put(:classify, fn _ -> {:ok, @classification} end)
        |> Keyword.put(:max_pages, 1)

      log = capture_log(fn -> assert {:ok, 1} = Client.run(opts) end)
      assert log =~ "waiting 3 s"
      assert_received {:slept, 3000}
    end

    test "a limited submission is sent again after the wait", %{opts: opts} do
      ok = fn _, route -> {:ok, %{text: "t", regions: [], route: route, elapsed_ms: 1}} end
      opts = Keyword.put(opts, :process_route, ok)

      coordinator(ocr_unit(), [{429, "2"}, 201])
      assert {:ok, 1} = Client.run_once(opts)
      assert_received {:slept, 2000}
      assert_received {:posted, _}
      assert_received {:posted, _}

      # limited twice: reported
      coordinator(ocr_unit(), {429, "2"})
      assert {:error, {:submit, 429, _}} = Client.run_once(opts)
    end

    test "Req retries transient failures but leaves 429s to us" do
      req = Req.new()
      assert Client.retry?(req, %Req.Response{status: 503})
      refute Client.retry?(req, %Req.Response{status: 429})
      refute Client.retry?(req, %Req.Response{status: 404})
      assert Client.retry?(req, %Req.TransportError{reason: :closed})
      refute Client.retry?(req, %Req.TransportError{reason: :nxdomain})
      refute Client.retry?(req, %RuntimeError{})
    end
  end
end

defmodule GlamScribe.Volunteer.ClientModelsTest do
  # the layout model's path comes from app env
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub

  alias GlamScribe.HTTPStub
  alias GlamScribe.Volunteer.Client

  @opts [
    server: "http://ocr.test",
    token: "t",
    pipelines: ["lighton4b"],
    req_options: [retry: false]
  ]

  describe "ensure_models/1" do
    setup do
      path = Path.join(System.tmp_dir!(), "layout_#{System.unique_integer([:positive])}.onnx")
      GlamScribe.TestEnv.put_env(:layout_onnx, path)
      on_exit(fn -> File.rm(path) end)

      %{path: path}
    end

    test "a model missing from the Hub is an error and leaves no partial file", %{
      path: path
    } do
      HTTPStub.stub(&Plug.Conn.send_resp(&1, 404, "no"))
      assert {:error, {:layout_model, 404}} = Client.ensure_models(@opts)
      refute File.exists?(path) or File.exists?(path <> ".part")
    end

    test "bytes that don't match the pinned SHA-256 are refused", %{path: path} do
      HTTPStub.stub(&Plug.Conn.send_resp(&1, 200, "not the model"))
      assert {:error, {:layout_model, :checksum_mismatch}} = Client.ensure_models(@opts)
      refute File.exists?(path) or File.exists?(path <> ".part")
    end

    test "a failed download is an error and leaves no partial file", %{path: path} do
      HTTPStub.stub(&Req.Test.transport_error(&1, :closed))
      assert {:error, %Req.TransportError{reason: :closed}} = Client.ensure_models(@opts)
      refute File.exists?(path) or File.exists?(path <> ".part")
    end
  end
end
