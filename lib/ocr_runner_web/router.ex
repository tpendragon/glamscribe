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

  scope "/", OcrRunnerWeb do
    pipe_through :browser

    live "/", LibraryLive, :index
    live "/items/:id", ItemLive, :show
    get "/items/:id/text.txt", ItemTextController, :show
    live "/evals", EvalsLive, :index
    live "/evals/queue", EvalQueueLive, :index
    live "/evals/categories/:category", EvalCategoryLive, :show
    live "/evals/runs/:id", EvalRunLive, :show
    live "/evals/pages/:key", EvalPageLive, :show
  end

  pipeline :worker_auth do
    plug OcrRunnerWeb.Plugs.WorkerAuth
  end

  # Distributed OCR: authorized volunteer workers lease pages and post results
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through [:api, :worker_auth]

    post "/leases", WorkController, :lease
    post "/leases/:page_id", WorkController, :submit
  end

  # Public dataset access
  scope "/api/v1", OcrRunnerWeb.Api do
    pipe_through :api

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
