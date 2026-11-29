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

  scope "/", OcrRunnerWeb do
    pipe_through :browser

    get "/items/:id/text.txt", ItemTextController, :show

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

  pipeline :worker_auth do
    plug OcrRunnerWeb.Plugs.WorkerAuth
  end

  # Distributed OCR: authorized volunteer workers lease pages and post results
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through [:api, :worker_auth]

    post "/leases", WorkController, :lease
    post "/leases/:page_id", WorkController, :submit
    get "/demand", WorkController, :demand
  end

  # Public dataset access
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through :api

    get "/items/:id/pages.jsonl", DatasetController, :pages
  end

  # Operator dashboards, admins only (plug on the HTTP request, on_mount on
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
