defmodule OcrRunnerWeb.Router do
  use OcrRunnerWeb, :router

  import Oban.Web.Router
  import Phoenix.LiveDashboard.Router
  import OcrRunnerWeb.UserAuth, only: [fetch_current_scope: 2, require_admin: 2]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OcrRunnerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug :fetch_current_scope
    # the client's address, for LiveViews' per-IP limits
    plug :put_client_ip
  end

  pipeline :admin do
    plug :require_admin
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # The volunteer page runs ONNX models in a Web Worker; cross-origin
  # isolation gives onnxruntime-web SharedArrayBuffer, i.e. multi-threaded
  # WASM (layout detection ~4x faster). "credentialless" keeps cross-origin
  # IIIF images loading; browsers without it just stay single-threaded.
  pipeline :cross_origin_isolated do
    plug :put_isolation_headers
  end

  def put_isolation_headers(conn, _opts), do: OcrRunnerWeb.Isolation.put_headers(conn)
  def put_client_ip(conn, opts), do: OcrRunnerWeb.ClientIP.put_session(conn, opts)

  scope "/", OcrRunnerWeb do
    pipe_through :browser

    # data formats and downloads (see OcrRunnerWeb.DownloadController)
    get "/data", DataController, :show

    # admin sign-in (Google); see OcrRunnerWeb.AuthController
    get "/auth/:provider", AuthController, :request
    get "/auth/:provider/callback", AuthController, :callback
    delete "/logout", AuthController, :logout

    # public pages; admin-only controls in them check the scope again in
    # handle_event
    live_session :default, on_mount: [{OcrRunnerWeb.UserAuth, :mount_current_scope}] do
      live "/", LibraryLive, :index
      live "/items/:id", ItemLive, :show
      live "/evals", EvalsLive, :index
      live "/models", ModelsLive, :index
      live "/evals/queue", EvalQueueLive, :index
      live "/evals/routing", EvalRoutingLive, :index
      live "/evals/categories/:category", EvalCategoryLive, :show
      live "/evals/runs/:id", EvalRunLive, :show
      live "/evals/pages/:key", EvalPageLive, :show
    end
  end

  scope "/admin", OcrRunnerWeb.Admin do
    pipe_through [:browser, :admin]

    live_session :admin, on_mount: [{OcrRunnerWeb.UserAuth, :require_admin}] do
      live "/", IngestLive, :index
      live "/collections", CollectionsLive, :index
    end
  end

  # its own live_session, so navigating here is a full page load and the
  # isolation headers apply
  scope "/", OcrRunnerWeb do
    pipe_through [:browser, :cross_origin_isolated]

    live_session :contribute, on_mount: [{OcrRunnerWeb.UserAuth, :mount_current_scope}] do
      live "/contribute", ContributeLive, :index
    end
  end

  # per-IP limit first (no database work for floods), then per account
  pipeline :worker_auth do
    plug OcrRunnerWeb.Plugs.RateLimit, :ip
    plug OcrRunnerWeb.Plugs.WorkerAuth
    plug OcrRunnerWeb.Plugs.RateLimit, :token
  end

  pipeline :api_ip_limit do
    plug OcrRunnerWeb.Plugs.RateLimit, :ip
  end

  # Distributed OCR: authorized volunteer workers lease pages and post results
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through [:api, :worker_auth]

    post "/leases", WorkController, :lease
    post "/leases/:page_id", WorkController, :submit
    get "/demand", WorkController, :demand
  end

  # Public data: downloads and IIIF, no session, readable from any origin
  # (documented at /data)
  pipeline :public_data do
    plug OcrRunnerWeb.Plugs.CORS
  end

  scope "/", OcrRunnerWeb do
    pipe_through :public_data

    get "/items/:id/pages.jsonl", DownloadController, :pages
    get "/items/:id/text.txt", DownloadController, :text
    get "/items/:id/annotations.json", DownloadController, :annotations
    get "/collections/:slug/pages.jsonl", DownloadController, :collection_pages
    get "/collections/:slug/pages.jsonl.gz", DownloadController, :collection_pages_gz
    get "/iiif/items/:id/manifest.json", IIIFController, :manifest
    get "/iiif/items/:id/canvas/:n/annotations.json", IIIFController, :canvas_annotations

    options "/items/:id/*rest", DownloadController, :preflight
    options "/collections/:slug/*rest", DownloadController, :preflight
    options "/iiif/*rest", DownloadController, :preflight
  end

  # the first dataset URL: redirects to /items/:id/pages.jsonl (page/2)
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through [:public_data, :api_ip_limit]

    get "/items/:id/pages.jsonl", DatasetController, :pages
  end

  # Operator dashboards, admins only (plug on the HTTP request, on_mount on
  # Dev-only admin sign-in without Google (config/dev.exs sets
  # :dev_admin_login; the route isn't compiled into test or prod builds)
  if Application.compile_env(:ocr_runner, :dev_admin_login, false) do
    scope "/dev", OcrRunnerWeb do
      pipe_through :browser

      get "/sign-in", DevAuthController, :sign_in
    end
  end

  # the socket, and Oban Web's own resolver)
  scope "/dev" do
    pipe_through [:browser, :admin]

    live_dashboard "/dashboard",
      metrics: OcrRunnerWeb.Telemetry,
      on_mount: [{OcrRunnerWeb.UserAuth, :require_admin}]
  end

  scope "/" do
    pipe_through [:browser, :admin]

    oban_dashboard("/oban",
      resolver: OcrRunnerWeb.ObanResolver,
      on_mount: [{OcrRunnerWeb.UserAuth, :require_admin}]
    )
  end
end
