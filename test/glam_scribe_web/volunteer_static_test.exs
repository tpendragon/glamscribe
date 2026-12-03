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

  test "the command-line volunteer is served for /contribute's command to fetch", %{conn: conn} do
    assert get(conn, "/volunteer/cli.mjs").resp_body =~ "launchPersistentContext"

    assert get(build_conn(), "/volunteer/cli.sh").resp_body =~
             "exec node glamscribe-volunteer.mjs"

    dockerfile = File.read!(Path.expand("../../Dockerfile", __DIR__))
    assert dockerfile =~ "browser_worker/cli.mjs"
    assert dockerfile =~ "browser_worker/cli.sh"
    # (and in the build context: .dockerignore leaves out what it doesn't list)
    dockerignore = File.read!(Path.expand("../../.dockerignore", __DIR__))
    assert dockerignore =~ "\n!browser_worker/cli.mjs\n"
    assert dockerignore =~ "\n!browser_worker/cli.sh\n"
  end

  test "every module the worker imports from its own directory is served", %{conn: conn} do
    # a module missing from Endpoint.browser_worker_files is a 404 in the
    # browser, and the worker fails to load
    dir = Path.expand("../../browser_worker", __DIR__)

    imported =
      for f <- GlamScribeWeb.Endpoint.browser_worker_files(),
          String.ends_with?(f, ".js"),
          [_, name] <-
            Regex.scan(
              ~r/(?:from|import\()\s*["']\.\/([\w.]+\.js)["']/,
              File.read!(Path.join(dir, f))
            ),
          uniq: true,
          do: name

    assert "iiif_image.js" in imported

    for name <- imported do
      assert name in GlamScribeWeb.Endpoint.browser_worker_files(), "#{name} isn't served"
      assert get(conn, "/volunteer/" <> name).status == 200
    end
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
