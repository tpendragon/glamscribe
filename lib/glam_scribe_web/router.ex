defmodule GlamScribeWeb.Router do
  use GlamScribeWeb, :router

  import Oban.Web.Router
  import Phoenix.LiveDashboard.Router
  import GlamScribeWeb.UserAuth, only: [fetch_current_scope: 2, require_admin: 2]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {GlamScribeWeb.Layouts, :root}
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

  def put_isolation_headers(conn, _opts), do: GlamScribeWeb.Isolation.put_headers(conn)
  def put_client_ip(conn, opts), do: GlamScribeWeb.ClientIP.put_session(conn, opts)

  scope "/", GlamScribeWeb do
    pipe_through :browser

    # data formats and downloads (see GlamScribeWeb.DownloadController)
    get "/data", DataController, :show

    # admin sign-in (Google); see GlamScribeWeb.AuthController
    get "/auth/:provider", AuthController, :request
    get "/auth/:provider/callback", AuthController, :callback
    delete "/logout", AuthController, :logout

    # public pages; admin-only controls in them check the scope again in
    # handle_event
    live_session :default, on_mount: [{GlamScribeWeb.UserAuth, :mount_current_scope}] do
      live "/", LibraryLive, :index
      live "/items/:id", ItemLive, :show
      # anyone may ask for a manifest to be queued (GlamScribe.ManifestRequests)
      live "/request", RequestLive, :new
      live "/request/:public_id", RequestLive, :show
      # an institution's data: downloads, feeds, and how to show it on its own site
      live "/institutions", InstitutionsLive, :index
      live "/institutions/:domain", InstitutionLive, :show
      live "/highlights", HighlightsLive, :index
      live "/highlights/:domain", HighlightsLive, :institution
      live "/highlights/:domain/:slug", HighlightsLive, :show
      live "/evals", EvalsLive, :index
      live "/models", ModelsLive, :index
      live "/evals/queue", EvalQueueLive, :index
      live "/evals/routing", EvalRoutingLive, :index
      live "/evals/categories/:category", EvalCategoryLive, :show
      live "/evals/runs/:id", EvalRunLive, :show
      live "/evals/pages/:key", EvalPageLive, :show
    end
  end

  scope "/admin", GlamScribeWeb.Admin do
    pipe_through [:browser, :admin]

    live_session :admin, on_mount: [{GlamScribeWeb.UserAuth, :require_admin}] do
      live "/", IngestLive, :index
      live "/collections", CollectionsLive, :index
      live "/requests", RequestsLive, :index
      live "/volunteers/:id", VolunteerLive, :show
    end
  end

  # its own live_session, so navigating here is a full page load and the
  # isolation headers apply
  scope "/", GlamScribeWeb do
    pipe_through [:browser, :cross_origin_isolated]

    live_session :contribute, on_mount: [{GlamScribeWeb.UserAuth, :mount_current_scope}] do
      live "/contribute", ContributeLive, :index
    end
  end

  # per-IP limit first (no database work for floods), then per account
  pipeline :worker_auth do
    # (first, so every answer says it, refusals included)
    plug GlamScribeWeb.Plugs.WorkerVersion
    plug GlamScribeWeb.Plugs.RateLimit, :ip
    plug GlamScribeWeb.Plugs.WorkerAuth
    plug GlamScribeWeb.Plugs.RateLimit, :token
  end

  # anyone may ask for a manifest to be queued, as with /request (no token)
  scope "/api/v1", GlamScribeWeb.Api do
    pipe_through :api

    post "/manifest_requests", ManifestRequestController, :create
    get "/manifest_requests/:id", ManifestRequestController, :show
  end

  # "is there OCR for this manifest?", for viewer plugins and extensions:
  # readable from any origin, limited per address
  pipeline :public_lookup do
    plug GlamScribeWeb.Plugs.CORS
    plug GlamScribeWeb.Plugs.RateLimit, :ip
  end

  scope "/api/v1", GlamScribeWeb.Api do
    pipe_through [:api, :public_lookup]

    get "/lookup", LookupController, :show
    options "/lookup", LookupController, :preflight
  end

  # IIIF Content Search: readable from any origin, its own per-address limit
  pipeline :public_search do
    plug GlamScribeWeb.Plugs.CORS
    plug :put_nosniff
    plug GlamScribeWeb.Plugs.RateLimit, :search
  end

  def put_nosniff(conn, _opts),
    do: Plug.Conn.put_resp_header(conn, "x-content-type-options", "nosniff")

  scope "/iiif", GlamScribeWeb do
    pipe_through :public_search

    get "/items/:id/search/1", IIIFSearchController, :item_v1
    get "/items/:id/search/2", IIIFSearchController, :item_v2
    get "/search/1/:manifest", IIIFSearchController, :source_v1
    get "/search/2/:manifest", IIIFSearchController, :source_v2
  end

  # Distributed OCR: authorized volunteer workers lease pages and post results
  scope "/api/v1", GlamScribeWeb.Api do
    pipe_through [:api, :worker_auth]

    post "/leases", WorkController, :lease
    post "/leases/:page_id", WorkController, :submit
    get "/demand", WorkController, :demand
  end

  # Public data: downloads and IIIF, no session, readable from any origin
  # (documented at /data)
  pipeline :public_data do
    plug GlamScribeWeb.Plugs.CORS
  end

  scope "/", GlamScribeWeb do
    pipe_through :public_data

    get "/items/:id/pages.jsonl", DownloadController, :pages
    get "/items/:id/text.txt", DownloadController, :text
    get "/items/:id/annotations.json", DownloadController, :annotations
    get "/items/:id/alto.zip", DownloadController, :alto_zip
    get "/items/:id/hocr.zip", DownloadController, :hocr_zip
    get "/collections/:slug/pages.jsonl", DownloadController, :collection_pages
    get "/collections/:slug/pages.jsonl.gz", DownloadController, :collection_pages_gz
    get "/institutions/:domain/pages.jsonl", DownloadController, :institution_pages
    get "/institutions/:domain/pages.jsonl.gz", DownloadController, :institution_pages_gz
    get "/iiif/items/:id/manifest.json", IIIFController, :manifest
    get "/iiif/items/:id/canvas/:n/annotations.json", IIIFController, :canvas_annotations
    get "/iiif/items/:id/canvas/:n/text.txt", IIIFController, :canvas_text
    get "/iiif/items/:id/canvas/:n/alto.xml", IIIFController, :canvas_alto
    get "/iiif/items/:id/canvas/:n/hocr.html", IIIFController, :canvas_hocr
    get "/iiif/items/:id/transcription.json", IIIFController, :transcription
    # the same OCR addressed by the source manifest's ids (always 200)
    get "/iiif/annotations", SourceAnnotationsController, :canvas
    get "/iiif/transcription", SourceAnnotationsController, :manifest

    get "/iiif/items/:id/transcription/canvas/:n/annotations.json",
        IIIFController,
        :transcription_page

    # IIIF Change Discovery: whose OCR changed since (GlamScribeWeb.DiscoveryController)
    get "/iiif/discovery/collection.json", DiscoveryController, :collection
    get "/iiif/discovery/page/:page", DiscoveryController, :page
    get "/iiif/discovery/institutions/:domain/collection.json", DiscoveryController, :collection
    get "/iiif/discovery/institutions/:domain/page/:page", DiscoveryController, :page

    options "/items/:id/*rest", DownloadController, :preflight
    options "/collections/:slug/*rest", DownloadController, :preflight
    options "/institutions/:domain/*rest", DownloadController, :preflight
    options "/iiif/*rest", DownloadController, :preflight
  end

  # Dev-only admin sign-in without Google (config/dev.exs sets
  # :dev_admin_login; the route isn't compiled into test or prod builds)
  if Application.compile_env(:glam_scribe, :dev_admin_login, false) do
    scope "/dev", GlamScribeWeb do
      pipe_through :browser

      get "/sign-in", DevAuthController, :sign_in
    end
  end

  # Operator dashboards, admins only (plug on the HTTP request, on_mount on
  # the socket, and Oban Web's own resolver)
  scope "/dev" do
    pipe_through [:browser, :admin]

    live_dashboard "/dashboard",
      metrics: GlamScribeWeb.Telemetry,
      on_mount: [{GlamScribeWeb.UserAuth, :require_admin}]
  end

  scope "/" do
    pipe_through [:browser, :admin]

    oban_dashboard("/oban",
      resolver: GlamScribeWeb.ObanResolver,
      on_mount: [{GlamScribeWeb.UserAuth, :require_admin}]
    )
  end
end
