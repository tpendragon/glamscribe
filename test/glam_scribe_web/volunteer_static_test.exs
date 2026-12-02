defmodule GlamScribeWeb.VolunteerStaticTest do
  @moduledoc """
  `/volunteer`: the worker's own files are checked on every load; its
  libraries (npm packages, kocr/) are kept a day; none of it is a .wasm, which
  browsers fetch from jsDelivr (browser_worker/ort_cdn.js).
  """
  # one test turns serving off in app env: not async
  use GlamScribeWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "the worker's own modules revalidate each load", %{conn: conn} do
    conn = get(conn, "/volunteer/ort_cdn.js")
    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["public"]
    # served cross-origin isolated, like the rest of the worker
    assert get_resp_header(conn, "cross-origin-embedder-policy") == ["credentialless"]
  end

  test "its libraries are kept a day", %{conn: conn} do
    conn = get(conn, "/volunteer/kocr/pipeline.py")
    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == [GlamScribeWeb.Endpoint.library_cache()]
    assert GlamScribeWeb.Endpoint.library_cache() =~ "max-age=86400"
  end

  test "a deployment that doesn't serve the worker says so on /contribute", %{conn: conn} do
    GlamScribe.TestEnv.put_env(:serve_browser_worker, false)
    {:ok, _, token} = GlamScribe.Volunteer.register("Hopper")
    {:ok, view, _} = live(conn, ~p"/contribute")
    render_hook(view, "restore", %{"token" => token})
    render_hook(view, "capabilities", %{"webgpu" => false})
    assert has_element?(view, "#no-browser-worker")
  end

  test "ort_cdn.js is in the image and the image has no .wasm" do
    dockerfile = File.read!(Path.expand("../../Dockerfile", __DIR__))
    assert dockerfile =~ "COPY browser_worker/*.js"
    assert dockerfile =~ "find node_modules -name '*.wasm' -delete"
  end
end
