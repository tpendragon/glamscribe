defmodule OcrRunnerWeb.Router do
  use OcrRunnerWeb, :router

  import Oban.Web.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {OcrRunnerWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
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

    live "/", LibraryLive, :index
    live "/items/:id", ItemLive, :show
    get "/data", DataController, :show
    live "/evals", EvalsLive, :index
    live "/models", ModelsLive, :index
    live "/evals/queue", EvalQueueLive, :index
    live "/evals/routing", EvalRoutingLive, :index
    live "/evals/categories/:category", EvalCategoryLive, :show
    live "/evals/runs/:id", EvalRunLive, :show
    live "/evals/pages/:key", EvalPageLive, :show
  end

  # admin-only: move into the :admin live_session on merge
  scope "/admin", OcrRunnerWeb.Admin do
    pipe_through :browser

    live "/collections", CollectionsLive, :index
  end

  # its own live_session, so navigating here is a full page load and the
  # isolation headers apply
  scope "/", OcrRunnerWeb do
    pipe_through [:browser, :cross_origin_isolated]

    live_session :contribute do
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
    get "/iiif/items/:id/manifest.json", IIIFController, :manifest
    get "/iiif/items/:id/canvas/:n/annotations.json", IIIFController, :canvas_annotations

    options "/items/:id/*rest", DownloadController, :preflight
    options "/collections/:slug/*rest", DownloadController, :preflight
    options "/iiif/*rest", DownloadController, :preflight
  end

  # the first dataset URL: redirects to /items/:id/pages.jsonl (page/2)
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through :public_data

    get "/items/:id/pages.jsonl", DatasetController, :pages
  end

  # Enable LiveDashboard in development
  if Application.compile_env(:ocr_runner, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: OcrRunnerWeb.Telemetry
    end

    scope "/" do
      pipe_through :browser

      oban_dashboard("/oban")
    end
  end
end
