defmodule GlamScribeWeb.ContributeLive do
  @moduledoc """
  Public face of distributed OCR: live progress, a leaderboard, the
  activity feed, and a one-click "contribute from this browser" panel.

  The browser side lives in `browser_worker/worker.js` (a Web Worker that
  leases pages, OCRs them with WebGPU and posts results back). The
  `.VolunteerWorker` hook below starts and stops it and relays its progress
  here; the server only ever sees results through the normal API.

  The totals and leaderboard come from `GlamScribe.Volunteer.SummaryCache`
  (computed at most once per interval for every viewer). Submissions and
  the worker's "routed" events only schedule a refresh (at most one per
  interval per viewer), so neither viewers nor a client looping events
  multiply the queries. Registering is limited per client IP
  (`Volunteer.register/2`), as is checking a pasted token (the API's
  per-IP limit, `GlamScribeWeb.Plugs.RateLimit`).
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.Volunteer
  alias GlamScribe.Volunteer.SummaryCache
  alias GlamScribeWeb.{ClientIP, PipelineVisibility, UserAuth}

  @models [
    {"LightOnOCR-3 1B · 730 MB download · ~4 GB memory", "tpendragon/LightOnOCR-3-1B-ONNX"},
    {"LightOnOCR-3 4B (Japanese woodblock, Chinese tables) · 3.3 GB download · ~12 GB memory · 32 GB+ machines",
     "tpendragon/LightOnOCR-3-4B-ONNX"},
    {"Chandra OCR 2 (typescript, English and Hebrew print, Chinese contents pages, Latin manuscripts, more) · 3.3 GB download · ~12 GB memory · 32 GB+ machines",
     "tpendragon/chandra-ocr-2-ONNX"},
    {"Nemotron Parse 0.6B (modern Greek) · 470 MB download · ~3 GB memory",
     "tpendragon/Nemotron-3.5-Parse-ONNX"},
    {"Kraken PP-OCRv6 (manuscripts: Latin, Hebrew, Arabic, Greek scripts) · 110 MB download · ~3 GB memory · no GPU needed",
     "tpendragon/kraken-ppocrv6-medium-ONNX"}
  ]

  # what's ticked to start with: the 4B only if the volunteer opts in
  @default_models ["tpendragon/LightOnOCR-3-1B-ONNX"]

  @impl true
  def mount(_params, session, socket) do
    if connected?(socket), do: Volunteer.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Contribute")
     # admins see the command-line worker and every pipeline; the public
     # sees browser models and a count of the rest
     |> assign(:admin?, UserAuth.admin?(socket))
     |> assign(:registration, Volunteer.registration())
     |> assign(:browser_worker?, Application.get_env(:glam_scribe, :serve_browser_worker, false))
     |> assign(:models, @models)
     |> assign(:me, nil)
     |> assign(:token, nil)
     |> assign(:new_token, nil)
     |> assign(:webgpu, nil)
     |> assign(:phone?, false)
     |> assign(:phone_anyway?, false)
     |> assign(:running, false)
     |> assign(:status, nil)
     |> assign(:session, %{pages: 0, sorted: 0, last: nil})
     |> assign(:join_form, to_form(%{"name" => ""}, as: :join))
     |> assign(:allowed, @default_models)
     # institution domains this volunteer prefers ([]: any, in queue order);
     # remembered in localStorage by the hook
     |> assign(:chosen_institutions, [])
     |> assign(:hosting, nil)
     |> assign(:refresh_scheduled, false)
     # events only arrive over the websocket, where this is set
     |> assign(:client_ip, if(connected?(socket), do: ClientIP.from_socket(socket, session)))
     |> load_summary()}
  end

  defp load_summary(socket) do
    s = SummaryCache.get()

    socket
    |> assign_summary(s)
    |> stream(:activity, s.recent, reset: true)
  end

  defp assign_summary(socket, summary) do
    summary = Map.delete(summary, :recent)

    summary =
      if socket.assigns.admin?,
        do: summary,
        else: Map.update!(summary, :demand, &Volunteer.public_demand/1)

    assign(socket, :summary, summary)
  end

  # --- joining ----------------------------------------------------------

  @impl true
  def handle_event("validate_join", %{"join" => params}, socket) do
    {:noreply, assign(socket, :join_form, to_form(params, as: :join))}
  end

  def handle_event("join", %{"join" => %{"name" => name} = params}, socket) do
    if socket.assigns.registration == :open do
      case Volunteer.register(name, ip: socket.assigns.client_ip) do
        {:ok, account, token} ->
          {:noreply,
           socket
           |> assign(me: account.name, token: token, new_token: token)
           |> push_event("store_token", %{token: token})}

        {:error, {:rate_limited, secs}} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             "Too many new volunteers from your network just now; try again in #{wait(secs)}."
           )}

        {:error, cs} ->
          {:noreply, assign(socket, :join_form, to_form(cs, as: :join, action: :insert))}
      end
    else
      {:noreply, assign(socket, :join_form, to_form(params, as: :join))}
    end
  end

  # the hook offers a token saved in this browser (or pasted by the user)
  # the hook sends the saved token on mount and again after a reconnect (a
  # deploy restarts the server under it); `resume` says the volunteer was
  # running, so they rejoin the queue without pressing Start again
  def handle_event("restore", %{"token" => token} = params, socket) when is_binary(token) do
    with :ok <- GlamScribeWeb.Plugs.RateLimit.check_ip(socket.assigns.client_ip),
         {:ok, name} <- Volunteer.worker_for_token(String.trim(token)) do
      socket =
        socket
        |> assign(me: name, token: String.trim(token))
        |> push_event("store_token", %{token: String.trim(token)})

      {:noreply, resume(socket, params["resume"])}
    else
      {:error, secs} ->
        {:noreply,
         socket
         |> put_flash(:error, "Too many attempts; try again in #{wait(secs)}.")
         |> push_event("retry_restore", %{after_ms: secs * 1000})}

      :error ->
        {:noreply,
         socket |> put_flash(:error, "That token isn't valid.") |> push_event("forget_token", %{})}
    end
  end

  def handle_event("forget", _params, socket) do
    {:noreply,
     socket
     |> assign(me: nil, token: nil, new_token: nil, running: false, status: nil)
     |> push_event("stop", %{})
     |> push_event("forget_token", %{})}
  end

  def handle_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, :new_token, nil)}

  def handle_event("capabilities", %{"webgpu" => webgpu} = caps, socket),
    do:
      {:noreply,
       socket |> assign(:webgpu, webgpu == true) |> assign(:phone?, caps["mobile"] == true)}

  # a phone's tab is killed (and reloaded) when the reading models outgrow its
  # memory; someone with a big tablet can still try
  def handle_event("phone_anyway", _params, socket),
    do: {:noreply, assign(socket, :phone_anyway?, true)}

  # --- running ------------------------------------------------------------

  # the models this volunteer is willing to run; the worker loads one only
  # when pages are waiting for it
  def handle_event("start", params, socket) do
    if socket.assigns.token do
      {:noreply, run(socket, params["run"], true)}
    else
      {:noreply, socket}
    end
  end

  # the boxes as they're ticked, so the terminal command matches them
  # (while running they're disabled, and the run's choices stand)
  def handle_event("pick", params, socket) do
    run = params["run"] || %{}
    known = Enum.map(@models, &elem(&1, 1))

    {:noreply,
     assign(socket,
       # in the page's order, however they were ticked
       allowed: Enum.filter(known, &(&1 in List.wrap(run["models"]))),
       chosen_institutions: domains(run["institutions"])
     )}
  end

  # the preference saved in this browser (the hook sends it on mount)
  def handle_event("institutions_pref", %{"institutions" => list}, socket),
    do: {:noreply, assign(socket, :chosen_institutions, domains(list))}

  def handle_event("worker", %{"type" => "hosting", "model" => model}, socket),
    do: {:noreply, assign(socket, :hosting, model)}

  def handle_event("stop", _params, socket) do
    {:noreply,
     socket |> assign(running: false, hosting: nil, status: "Stopped.") |> push_event("stop", %{})}
  end

  def handle_event("worker", %{"type" => "log", "msg" => msg}, socket),
    do: {:noreply, assign(socket, :status, msg)}

  def handle_event("worker", %{"type" => "result"} = r, socket) do
    last = %{
      text: String.slice(r["text"] || "", 0, 600),
      image_url: r["image_url"],
      seconds: r["seconds"],
      ok: r["status"] == 201
    }

    session = %{socket.assigns.session | pages: socket.assigns.session.pages + 1, last: last}
    {:noreply, assign(socket, :session, session)}
  end

  # a count for this browser; the totals catch up at the next refresh
  def handle_event("worker", %{"type" => "routed"}, socket) do
    session = Map.update!(socket.assigns.session, :sorted, &(&1 + 1))
    {:noreply, socket |> assign(:session, session) |> schedule_refresh()}
  end

  def handle_event("worker", %{"type" => "error", "msg" => msg}, socket),
    do:
      {:noreply, assign(socket, running: false, status: "Stopped: " <> String.slice(msg, 0, 200))}

  def handle_event("worker", _other, socket), do: {:noreply, socket}

  # --- live updates -------------------------------------------------------

  @impl true
  def handle_info({:contribution, event}, socket) do
    {:noreply,
     socket
     |> stream_insert(:activity, event, at: 0, limit: 20)
     |> schedule_refresh()}
  end

  def handle_info(:refresh_summary, socket) do
    {:noreply, socket |> assign(:refresh_scheduled, false) |> assign_summary(SummaryCache.get())}
  end

  # at most one refresh per interval per viewer, read from the shared cache
  # (an interval of 0, in tests, refreshes at once)
  defp schedule_refresh(socket) do
    case SummaryCache.interval_ms() do
      0 ->
        assign_summary(socket, SummaryCache.get())

      _ms when socket.assigns.refresh_scheduled ->
        socket

      ms ->
        Process.send_after(self(), :refresh_summary, ms)
        assign(socket, :refresh_scheduled, true)
    end
  end

  # --- view -----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:contribute} full_bleed>
      <section class="relative overflow-hidden bg-stone-900 text-stone-100">
        <div class="absolute inset-0 opacity-[0.07] [background-image:radial-gradient(circle_at_1px_1px,white_1px,transparent_0)] [background-size:18px_18px]">
        </div>
        <div class="relative mx-auto grid grid-cols-[minmax(0,1fr)] max-w-7xl gap-8 px-4 py-12 md:grid-cols-[minmax(0,1.4fr)_minmax(0,1fr)] md:items-end">
          <div>
            <p class="text-xs font-semibold uppercase tracking-[0.2em] text-amber-300">
              Collections from university libraries
            </p>
            <h1 class="mt-3 font-serif text-4xl leading-tight tracking-tight md:text-5xl">
              Help read the collections.
            </h1>
            <p class="mt-4 max-w-xl text-stone-300">
              Lend your computer's graphics card for a while. Pages from digitized books,
              manuscripts and ephemera are transcribed right here in your browser, checked
              against pages whose text we know, and published as an open dataset anyone can use.
            </p>
          </div>
          <div>
            <dl id="totals" class="grid grid-cols-3 gap-3">
              <.stat id="stat-done" value={@summary.pages_done} label="pages transcribed" />
              <.stat id="stat-open" value={@summary.pages_open} label="waiting for readers" />
              <.stat id="stat-volunteers" value={@summary.volunteers} label="volunteers" />
            </dl>
            <p id="queue" class="mt-3 text-xs text-stone-400">
              <span id="queue-route">{@summary.demand.to_route}</span>
              still to sort · <span id="queue-orphaned">{orphaned(@summary.demand)}</span>
              waiting for a model nobody is running
            </p>
            <p
              :if={!@admin? and @summary.demand.non_browser_waiting > 0}
              id="queue-non-browser"
              class="mt-1 text-xs text-stone-400"
            >
              <span class="tabular-nums">{@summary.demand.non_browser_waiting}</span>
              {if @summary.demand.non_browser_waiting == 1, do: "page is", else: "pages are"} waiting for {PipelineVisibility.neutral()}
            </p>
          </div>
        </div>
      </section>

      <div class="mx-auto grid grid-cols-[minmax(0,1fr)] max-w-7xl gap-6 px-4 py-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.1fr)]">
        <%!-- left: this browser --%>
        <section
          id="volunteer-panel"
          phx-hook=".VolunteerWorker"
          class="rounded-xl border border-stone-200 bg-white p-5 shadow-sm"
        >
          <h2 class="flex items-center gap-2 text-lg font-semibold">
            <.icon name="hero-cpu-chip" class="size-5 text-amber-600" /> Contribute from this browser
          </h2>

          <%= cond do %>
            <% @me -> %>
              <div id="signed-in" class="mt-3 flex items-center justify-between text-sm">
                <span>
                  Reading as <strong id="me">{@me}</strong>
                </span>
                <button id="forget" phx-click="forget" class="text-stone-400 hover:text-stone-700">
                  sign out
                </button>
              </div>

              <div
                :if={@new_token}
                id="new-token"
                class="mt-4 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm"
              >
                <p class="font-medium text-amber-900">Your volunteer token</p>
                <p class="mt-1 text-amber-800">
                  Saved in this browser. Copy it if you want to read from another browser
                  too; it isn't shown again.
                </p>
                <code class="mt-2 block break-all rounded bg-white px-2 py-1 font-mono text-xs">
                  {@new_token}
                </code>
                <button
                  id="dismiss-token"
                  phx-click="dismiss_token"
                  class="mt-2 text-xs text-amber-700 underline"
                >
                  I've saved it
                </button>
              </div>

              <p
                :if={@webgpu == false}
                id="no-webgpu"
                class="mt-4 rounded-lg bg-stone-100 p-3 text-sm text-stone-600"
              >
                This browser doesn't offer WebGPU, which in-browser reading needs. Try a recent
                Chrome or Edge{if @admin?, do: ", or use the command-line worker below", else: ""}.
              </p>

              <div
                :if={@webgpu != false and @phone? and !@phone_anyway?}
                id="phone-notice"
                class="mt-4 rounded-lg bg-amber-50 p-3 text-sm text-amber-900 ring-1 ring-amber-200"
              >
                <p>
                  Reading pages takes models of a few hundred megabytes, more memory than a phone
                  gives a browser tab, so the tab would crash and reload. Please volunteer from a
                  laptop or desktop with Chrome or Edge.
                </p>
                <button
                  type="button"
                  id="phone-anyway"
                  phx-click="phone_anyway"
                  class="mt-2 text-xs font-medium text-amber-800 underline decoration-amber-400 underline-offset-2 transition hover:text-amber-950"
                >
                  Try anyway (large tablets)
                </button>
              </div>

              <p
                :if={!@browser_worker?}
                id="no-browser-worker"
                class="mt-4 rounded-lg bg-stone-100 p-3 text-sm text-stone-600"
              >
                The in-browser worker isn't served by this deployment.
              </p>

              <form
                :if={@browser_worker? and @webgpu != false and (!@phone? or @phone_anyway?)}
                id="run-form"
                phx-change="pick"
                phx-submit="start"
                class="mt-4 space-y-3"
              >
                <fieldset>
                  <legend class="text-sm font-medium text-stone-800">
                    Models you're willing to run
                  </legend>
                  <p class="text-xs text-stone-500">
                    Your browser always helps sort pages (a 10 MB model). It downloads a
                    reading model only while pages are waiting for one of these.
                  </p>
                  <label
                    :for={{label, id} <- @models}
                    class="mt-2 flex items-center gap-2 text-sm"
                  >
                    <input
                      type="checkbox"
                      name="run[models][]"
                      value={id}
                      checked={id in @allowed}
                      disabled={@running}
                      class="size-4 rounded border-stone-300 accent-stone-900"
                    />
                    {label}
                    <span
                      :if={@hosting == id}
                      id="hosting"
                      class="rounded-full bg-amber-100 px-2 py-0.5 text-[11px] font-medium text-amber-800"
                    >
                      hosting now
                    </span>
                  </label>
                </fieldset>
                <fieldset id="institution-choice">
                  <legend class="text-sm font-medium text-stone-800">Whose pages?</legend>
                  <p id="institution-hint" class="text-xs text-stone-500">
                    Leave every box empty to read pages from any library, in the order they
                    arrived. Tick some to read only their pages.
                  </p>
                  <label
                    :for={inst <- institution_choices(@summary.institutions, @chosen_institutions)}
                    id={"institution-#{inst.domain}"}
                    class="mt-2 flex items-center gap-2 text-sm"
                  >
                    <input
                      type="checkbox"
                      name="run[institutions][]"
                      value={inst.domain}
                      checked={inst.domain in @chosen_institutions}
                      disabled={@running}
                      aria-describedby="institution-hint"
                      class="size-4 rounded border-stone-300 accent-stone-900"
                    />
                    {inst.name}
                    <span class="text-xs tabular-nums text-stone-500">
                      {inst.waiting} {if inst.waiting == 1, do: "page", else: "pages"} waiting
                    </span>
                  </label>
                  <p
                    :if={institution_choices(@summary.institutions, @chosen_institutions) == []}
                    id="no-institutions"
                    class="mt-2 text-xs text-stone-500"
                  >
                    No pages are waiting right now.
                  </p>
                </fieldset>
                <div class="flex items-center gap-3">
                  <button
                    :if={!@running}
                    id="start"
                    type="submit"
                    class="inline-flex items-center gap-2 rounded-lg bg-stone-900 px-4 py-2 text-sm font-semibold text-white transition hover:-translate-y-px hover:bg-stone-700"
                  >
                    <.icon name="hero-play-mini" class="size-4" /> Start reading
                  </button>
                  <button
                    :if={@running}
                    id="stop"
                    type="button"
                    phx-click="stop"
                    class="inline-flex items-center gap-2 rounded-lg border border-stone-300 px-4 py-2 text-sm font-semibold transition hover:bg-stone-50"
                  >
                    <.icon name="hero-stop-mini" class="size-4" /> Stop
                  </button>
                  <span :if={@running} class="relative flex size-2.5">
                    <span class="absolute inline-flex size-full animate-ping rounded-full bg-amber-400 opacity-75"></span>
                    <span class="relative inline-flex size-2.5 rounded-full bg-amber-500"></span>
                  </span>
                </div>
              </form>

              <.terminal_command
                :if={@token && @browser_worker? && !@phone?}
                token={@token}
                models={@allowed}
                institutions={@chosen_institutions}
              />

              <div id="session" class="mt-5 border-t border-stone-100 pt-4">
                <p id="status" class="min-h-5 text-sm text-stone-500">{@status}</p>
                <p class="mt-1 text-sm">
                  <span id="session-pages" class="font-semibold tabular-nums">{@session.pages}</span>
                  pages read and
                  <span id="session-sorted" class="font-semibold tabular-nums">
                    {@session.sorted}
                  </span>
                  sorted in this session
                </p>
                <div :if={@session.last} id="last-page" class="mt-3 flex gap-3">
                  <img
                    src={@session.last.image_url}
                    class="h-40 w-28 shrink-0 rounded border border-stone-200 object-cover"
                    alt="last page"
                  />
                  <pre class="max-h-40 flex-1 overflow-auto whitespace-pre-wrap rounded bg-stone-50 p-2 font-serif text-xs leading-relaxed text-stone-700">{@session.last.text}</pre>
                </div>
              </div>
            <% @registration == :open -> %>
              <p class="mt-2 text-sm text-stone-600">
                Pick a name for the leaderboard. You'll get a token that this browser
                remembers; no email or password.
              </p>
              <.form
                for={@join_form}
                id="join-form"
                phx-change="validate_join"
                phx-submit="join"
                class="mt-4 flex items-start gap-2"
              >
                <div class="flex-1">
                  <.input field={@join_form[:name]} placeholder="Your name or handle" />
                </div>
                <button
                  id="join"
                  type="submit"
                  class="mt-1 rounded-lg bg-stone-900 px-4 py-2 text-sm font-semibold text-white transition hover:bg-stone-700"
                >
                  Join
                </button>
              </.form>
              <.token_form />
            <% true -> %>
              <p id="invite-only" class="mt-2 text-sm text-stone-600">
                Volunteering is by invitation for now. If you've been given a token, paste it here.
              </p>
              <.token_form />
          <% end %>

          <details :if={@admin?} id="cli-instructions" class="mt-6 text-sm text-stone-600">
            <summary class="cursor-pointer font-medium text-stone-800">
              Command-line worker (admin-issued tokens; faster, more accurate models)
            </summary>
            <pre class="mt-2 relative overflow-x-auto rounded bg-stone-900 p-3 text-xs text-stone-100"><code phx-no-curly-interpolation>mix ocr.fetch_models chandra2-q4
    llama-server --models-preset native/llama/models.ini --port 8090 &amp;
    OCR_RUNTIME=gguf mix ocr.volunteer --server <%= GlamScribeWeb.Endpoint.url() %> --token YOUR_TOKEN</code></pre>
          </details>
        </section>

        <%!-- right: everyone --%>
        <section class="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <h2 class="flex items-center gap-2 text-lg font-semibold">
            <.icon name="hero-signal" class="size-5 text-amber-600" /> Live activity
          </h2>
          <ul id="activity" phx-update="stream" class="mt-3 divide-y divide-stone-100">
            <li id="no-activity" class="hidden py-6 text-center text-sm text-stone-400 only:block">
              No contributions yet. Be the first.
            </li>
            <li
              :for={{dom_id, e} <- @streams.activity}
              id={dom_id}
              class="flex items-center gap-3 py-2 motion-safe:animate-[fadein_.4s_ease-out]"
            >
              <img
                src={thumb(e.image_service)}
                loading="lazy"
                class="size-12 shrink-0 rounded border border-stone-200 object-cover"
                alt=""
              />
              <div class="min-w-0 flex-1 text-sm">
                <p class="truncate">
                  <strong>{e.worker}</strong>
                  <span class="text-stone-500">read</span>
                  <.link
                    id={"#{dom_id}-page"}
                    navigate={~p"/items/#{e.item_id}?page=#{e.canvas_index + 1}"}
                    class="text-stone-500 underline decoration-stone-300 underline-offset-2 transition-colors hover:text-stone-900 hover:decoration-stone-500"
                  >
                    p. {e.canvas_index + 1}
                  </.link>
                  <span class="text-stone-500">of</span>
                  <.link navigate={~p"/items/#{e.item_id}"} class="hover:underline">
                    {e.label || e.item_id}
                  </.link>
                </p>
                <p class="text-xs text-stone-400">
                  {e.chars} characters · {model_name(
                    PipelineVisibility.label(e.pipeline, @current_scope)
                  )} · {ago(e.at)}
                </p>
              </div>
              <.status_badge status={e.status} />
            </li>
          </ul>
        </section>
      </div>

      <section class="mx-auto max-w-7xl px-4 pb-6">
        <div class="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <h2 class="flex items-center gap-2 text-lg font-semibold">
            <.icon name="hero-queue-list" class="size-5 text-amber-600" /> Waiting for readers
          </h2>
          <p class="mt-1 text-xs text-stone-500">
            The page picker sends a page to a browser model wherever our evaluations show one
            reads that kind of page about as well as the best model.
            <%= if @admin? do %>
              Everything else waits for the command-line worker (admin-issued tokens), so it
              still gets the best reading.
            <% else %>
              Pages no browser model reads well enough wait for a better model.
            <% end %>
          </p>
          <div class="relative overflow-x-auto mt-3">
            <table id="demand" class="w-full text-sm">
              <thead class="text-left text-xs uppercase tracking-wide text-stone-400">
                <tr>
                  <th class="py-1 font-medium">Model</th>
                  <th class="py-1 text-right font-medium">Pages waiting</th>
                  <th class="py-1 text-right font-medium">Readers online</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-stone-100">
                <tr id="demand-route">
                  <td class="py-1.5">
                    Page picker <span class="text-stone-400">(any browser)</span>
                  </td>
                  <td class="py-1.5 text-right tabular-nums">{@summary.demand.to_route}</td>
                  <td class="py-1.5 text-right tabular-nums">{@summary.demand.sorters}</td>
                </tr>
              </tbody>
              <tbody
                :for={
                  {group, title, note} <-
                    [{:browser, "Read in a browser", "start reading above"}] ++
                      if(@admin?,
                        do: [
                          {:cli, "Queued for the command-line worker",
                           "no browser model is close enough on these"}
                        ],
                        else: []
                      )
                }
                id={"demand-#{group}"}
                class="divide-y divide-stone-100"
              >
                <tr>
                  <th colspan="3" class="pt-4 pb-1 text-left text-xs font-semibold text-stone-600">
                    {title} <span class="font-normal text-stone-400">· {note}</span>
                  </th>
                </tr>
                <tr
                  :if={demand_group(@summary.demand, group) == []}
                  id={"demand-#{group}-empty"}
                >
                  <td colspan="3" class="py-1.5 text-xs text-stone-400">Nothing waiting.</td>
                </tr>
                <tr :for={row <- demand_group(@summary.demand, group)} id={"demand-#{row.pipeline}"}>
                  <td class="py-1.5">
                    <.pipeline id={row.pipeline} />
                    <span class="text-stone-400">{runs_where(row.pipeline)}</span>
                    <div class="mt-0.5 flex flex-wrap gap-1">
                      <span
                        :for={r <- row.reasons}
                        class="rounded bg-stone-100 px-1.5 py-0.5 text-[11px] text-stone-600"
                      >
                        {GlamScribe.PageRouter.describe_reason(r.reason)} · {r.pages}
                      </span>
                    </div>
                  </td>
                  <td class="py-1.5 text-right align-top tabular-nums">{row.waiting}</td>
                  <td class="py-1.5 text-right align-top tabular-nums">
                    <%= if row.hosts == 0 do %>
                      <span class="rounded-full bg-rose-50 px-2 py-0.5 text-[11px] font-medium text-rose-700">
                        nobody running it
                      </span>
                    <% else %>
                      {row.hosts}
                    <% end %>
                  </td>
                </tr>
              </tbody>
              <tbody :if={!@admin?} id="demand-non-browser">
                <tr>
                  <td class="pt-4 pb-1.5 text-xs text-stone-500">
                    Waiting for {PipelineVisibility.neutral()}
                  </td>
                  <td
                    id="demand-non-browser-count"
                    class="pt-4 pb-1.5 text-right align-top tabular-nums"
                  >
                    {@summary.demand.non_browser_waiting}
                  </td>
                  <td></td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </section>

      <div class="mx-auto grid max-w-7xl grid-cols-[minmax(0,1fr)] gap-6 px-4 pb-12 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.1fr)]">
        <section class="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <h2 class="flex items-center gap-2 text-lg font-semibold">
            <.icon name="hero-trophy" class="size-5 text-amber-600" /> Volunteers
          </h2>
          <p class="mt-1 text-xs text-stone-500">
            Accuracy is measured on hidden pages whose text is already known.
          </p>
          <div class="relative overflow-x-auto mt-3">
            <table id="leaderboard" class="w-full text-sm">
              <thead class="text-left text-xs uppercase tracking-wide text-stone-400">
                <tr>
                  <th class="py-1 font-medium">Volunteer</th>
                  <th class="py-1 text-right font-medium">Pages</th>
                  <th class="py-1 text-right font-medium">Accuracy</th>
                </tr>
              </thead>
              <tbody class="divide-y divide-stone-100">
                <tr :for={row <- @summary.leaderboard} id={"lb-#{row.worker}"}>
                  <td class="py-1.5">{row.worker}</td>
                  <td class="py-1.5 text-right tabular-nums">{row.pages}</td>
                  <td class="py-1.5 text-right tabular-nums">
                    <.accuracy cer={row.mean_cer} n={row.gold_pages} />
                  </td>
                </tr>
                <tr :if={@summary.leaderboard == []}>
                  <td colspan="3" class="py-4 text-center text-stone-400">Nobody yet.</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section class="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <h2 class="flex items-center gap-2 text-lg font-semibold">
            <.icon name="hero-circle-stack" class="size-5 text-amber-600" /> The dataset
          </h2>
          <p class="mt-1 text-sm text-stone-600">
            Every finished page is published with its text, region boxes and full provenance
            (which model, which volunteer, how long it took) as JSON Lines.
          </p>
          <ul id="open-items" class="mt-3 space-y-3">
            <li :for={i <- @summary.open_items} id={"open-#{i.id}"} class="text-sm">
              <div class="flex items-baseline justify-between gap-2">
                <.link navigate={~p"/items/#{i.id}"} class="truncate font-medium hover:underline">
                  {i.label || i.id}
                </.link>
                <a
                  href={~p"/items/#{i.id}/pages.jsonl"}
                  class="shrink-0 text-xs text-amber-700 hover:underline"
                >
                  pages.jsonl
                </a>
              </div>
              <div class="mt-1 h-1.5 overflow-hidden rounded-full bg-stone-100">
                <div
                  class="h-full rounded-full bg-amber-500 transition-all duration-700"
                  style={"width: #{pct(i.done, i.done + i.open)}%"}
                >
                </div>
              </div>
              <p class="mt-0.5 text-xs text-stone-400">{i.done} done · {i.open} to go</p>
            </li>
            <li :if={@summary.open_items == []} class="text-sm text-stone-400">
              No items are open to volunteers right now.
            </li>
          </ul>
        </section>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".VolunteerWorker">
        // Starts/stops browser_worker/worker.js and relays its progress to the
        // LiveView. The token lives in localStorage so returning volunteers
        // don't have to sign up again.
        const KEY = "ocr_volunteer_token"
        const read = () => { try { return localStorage.getItem(KEY) } catch { return null } }
        const write = (v) => { try { v ? localStorage.setItem(KEY, v) : localStorage.removeItem(KEY) } catch {} }
        // which institutions' pages this volunteer prefers ([] = any, queue order)
        const INST = "ocr_volunteer_institutions"
        const readInst = () => { try { const v = JSON.parse(localStorage.getItem(INST) || "[]"); return Array.isArray(v) ? v : [] } catch { return [] } }
        const writeInst = (v) => { try { localStorage.setItem(INST, JSON.stringify(v || [])) } catch {} }

        // what this browser was running ({models, institutions}), kept until
        // the volunteer presses Stop, so a reload (a deploy's new assets) or a
        // reconnect (its server restart) rejoins the queue by itself
        const RUN = "ocr_volunteer_running"
        const readRun = () => { try { const v = JSON.parse(localStorage.getItem(RUN) || "null"); return v && typeof v === "object" ? v : null } catch { return null } }
        const writeRun = (v) => { try { v ? localStorage.setItem(RUN, JSON.stringify(v)) : localStorage.removeItem(RUN) } catch {} }

        // one reader per browser: /contribute open in two tabs would load the
        // models twice and fight over the GPU. The reading tab holds this
        // lock; another waits for it and takes over when that tab closes
        // (unless the volunteer pressed Stop there).
        const LOCK = "glamscribe-volunteer-worker"
        const WAITING = "Already reading in another tab of this browser. This tab takes over if that one closes."

        export default {
          mounted() {
            this.hello()

            this.el.addEventListener("submit", (e) => {
              if (e.target.id !== "token-form") return
              e.preventDefault()
              const token = new FormData(e.target).get("token")
              if (token) this.pushEvent("restore", { token })
            })

            this.handleEvent("store_token", ({ token }) => write(token))
            this.handleEvent("forget_token", () => { write(null); writeRun(null) })
            this.handleEvent("retry_restore", ({ after_ms }) => {
              clearTimeout(this.retry)
              this.retry = setTimeout(() => this.hello(), Math.max(1000, after_ms || 0))
            })
            this.handleEvent("stop", () => { writeRun(null); this.endRun() })
            this.handleEvent("start", ({ token, models, institutions }) => {
              writeInst(institutions)
              writeRun({ models, institutions })
              this.start(token, models, institutions)
            })
          },
          // the server process is new after a reconnect: tell it everything again
          reconnected() { this.hello() },
          destroyed() { clearTimeout(this.retry); this.endRun() },

          hello() {
            // phones: Client Hints where Chrome has them, else the user agent
            const mobile = navigator.userAgentData?.mobile ??
              /Android|iPhone|iPad|iPod|Mobile/i.test(navigator.userAgent)
            this.pushEvent("capabilities", { webgpu: !!navigator.gpu, mobile })
            const saved = read()
            const run = readRun()
            if (saved) this.pushEvent("restore", run ? { token: saved, resume: { ...run, alive: !!this.worker } } : { token: saved })
            const prefs = readInst()
            if (prefs.length) this.pushEvent("institutions_pref", { institutions: prefs })
          },

          start(token, models, institutions = []) {
            this.cfg = { coordinator: location.origin, token, models, institutions, device: "webgpu", maxSide: 1024, once: false }
            // this tab reads already (new settings) or has no Web Locks
            if (this.release || !navigator.locks) return this.spawn(this.cfg)
            // already waiting for the other tab (a reconnect starts us again)
            if (this.waitAbort) return this.send("worker", { type: "log", msg: WAITING })
            const ac = new AbortController()
            this.waitAbort = ac
            navigator.locks.request(LOCK, { ifAvailable: true }, (lock) => {
              if (lock) return this.hold()
              this.send("worker", { type: "log", msg: WAITING })
              navigator.locks.request(LOCK, { signal: ac.signal }, () => this.hold()).catch(() => {})
            }).catch(() => {})
          },
          // the lock is this tab's: read until endRun() lets it go
          hold() {
            this.waitAbort = null
            // the volunteer pressed Stop in the tab that had it: stop here too
            if (!readRun()) { this.send("stop", {}); return }
            this.spawn(this.cfg)
            return new Promise((release) => { this.release = release })
          },
          // the volunteer's run is over in this tab: stop waiting, stop the
          // worker, and let another tab have the lock
          endRun() {
            this.waitAbort?.abort()
            this.waitAbort = null
            this.stop()
            this.release?.()
            this.release = null
          },
          // also how the worker restarts itself after a GPU failure: it can't
          // reset a poisoned ONNX Runtime in place, so it hands us its config
          // (with the lease to retry) and we start a fresh one
          spawn(cfg) {
            this.stop()
            this.worker = new Worker("/volunteer/worker.js", { type: "module" })
            // the worker script didn't load (the site mid-deploy, say): try
            // again shortly rather than stopping the volunteer's run
            this.worker.onerror = (e) => {
              this.send("worker", { type: "log", msg: `the worker didn't start (${e.message || "it failed to load"}); trying again in 30 s` })
              this.stop()
              this.retrySpawn = setTimeout(() => this.spawn(cfg), 30_000)
            }
            this.worker.onmessage = ({ data }) => {
              if (data.type === "restart") {
                this.spawn(data.cfg)
              } else if (data.type === "result") {
                this.send("worker", {
                  type: "result", status: data.status, image_url: data.image_url,
                  text: (data.text || "").slice(0, 600),
                  seconds: Math.round((data.timings?.elapsed_ms || 0) / 100) / 10,
                })
              } else {
                this.send("worker", data)
              }
            }
            this.worker.postMessage(cfg)
          },
          stop() { clearTimeout(this.retrySpawn); this.worker?.terminate(); this.worker = null },
          // progress is only for the screen: while the page's connection is
          // down (a background tab's), drop it. A queued event would time out,
          // and LiveView recovers from that with a full reload, killing the
          // worker. The worker talks to the API itself and carries on.
          send(event, payload) {
            if (this.liveSocket.isConnected()) this.pushEvent(event, payload)
          },
        }
      </script>
    </Layouts.app>
    """
  end

  # `alive`: the browser's worker survived (a LiveView reconnect, not a
  # reload), so only this fresh server process needs to know it's running
  defp resume(socket, %{} = run), do: run(socket, run, run["alive"] != true)
  defp resume(socket, _), do: socket

  defp run(socket, run, spawn?) do
    run = if is_map(run), do: run, else: %{}
    known = Enum.map(@models, &elem(&1, 1))
    models = run["models"] |> List.wrap() |> Enum.filter(&(&1 in known))
    institutions = domains(run["institutions"])

    socket =
      assign(socket,
        running: true,
        allowed: models,
        chosen_institutions: institutions,
        status: if(spawn?, do: "Checking what's needed…", else: "Reconnected; still running.")
      )

    if spawn?,
      do:
        push_event(socket, "start", %{
          token: socket.assigns.token,
          models: models,
          institutions: institutions
        }),
      else: socket
  end

  # the same run from a terminal (browser_worker/cli.mjs): a command to copy,
  # with the ticked models and the volunteer's token (hidden on screen)
  attr :token, :string, required: true
  attr :models, :list, required: true
  attr :institutions, :list, required: true

  defp terminal_command(assigns) do
    command =
      GlamScribeWeb.VolunteerCommand.build(
        assigns.token,
        assigns.models,
        assigns.institutions,
        GlamScribeWeb.Endpoint.url()
      )

    assigns =
      assign(assigns,
        command: command,
        shown: GlamScribeWeb.VolunteerCommand.masked(command, assigns.token)
      )

    ~H"""
    <details id="cli-command" class="group mt-4 rounded-lg border border-stone-200 text-sm">
      <summary class="flex cursor-pointer select-none items-center gap-2 rounded-lg px-3 py-2 font-medium text-stone-800 transition hover:bg-stone-50">
        <.icon name="hero-command-line-mini" class="size-4 text-stone-500" />
        Run it from a terminal instead
        <.icon
          name="hero-chevron-down-mini"
          class="ml-auto size-4 text-stone-400 transition group-open:rotate-180"
        />
      </summary>
      <div class="space-y-2 border-t border-stone-200 px-3 py-3">
        <p class="text-xs text-stone-500">
          The same models in a headless Chromium, with no tab to keep open. Paste this into a
          terminal on a Mac or Linux machine. It uses the models and libraries ticked above,
          and keeps everything (Chromium, the models, Node.js if you don't have it) in
          ~/glamscribe-volunteer; run the same line again to start later.
        </p>
        <pre
          id="cli-command-text"
          class="whitespace-pre-wrap break-all rounded-md bg-stone-900 px-3 py-2 font-mono text-[11px] leading-relaxed text-stone-100"
        >{@shown}</pre>
        <div class="flex flex-wrap items-center gap-3">
          <button
            id="copy-cli-command"
            type="button"
            phx-hook=".CopyCommand"
            data-command={@command}
            class="inline-flex items-center gap-1.5 rounded-lg bg-stone-900 px-3 py-1.5 text-xs font-semibold text-white transition hover:-translate-y-px hover:bg-stone-700"
          >
            <.icon name="hero-clipboard-document-mini" class="size-4" />
            <span>Copy command</span>
          </button>
          <span class="text-xs text-stone-500">
            It includes your token: anyone with it can read pages under your name.
          </span>
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyCommand">
        export default {
          mounted() {
            this.el.addEventListener("click", async () => {
              const label = this.el.querySelector("span")
              try {
                await navigator.clipboard.writeText(this.el.dataset.command)
                label.textContent = "Copied"
              } catch {
                label.textContent = "Couldn't copy (the browser refused)"
              }
              clearTimeout(this.reset)
              this.reset = setTimeout(() => { label.textContent = "Copy command" }, 2000)
            })
          },
        }
      </script>
    </details>
    """
  end

  defp token_form(assigns) do
    ~H"""
    <form id="token-form" class="mt-4 flex gap-2 text-sm">
      <input
        name="token"
        type="password"
        autocomplete="off"
        placeholder="…or paste an existing token"
        class="flex-1 rounded-lg border border-stone-300 px-3 py-1.5"
      />
      <button type="submit" class="rounded-lg border border-stone-300 px-3 py-1.5 hover:bg-stone-50">
        Use token
      </button>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :value, :integer, required: true
  attr :label, :string, required: true

  defp stat(assigns) do
    ~H"""
    <div id={@id} class="rounded-lg bg-white/5 p-3 ring-1 ring-white/10">
      <dt class="text-[11px] leading-tight text-stone-400">{@label}</dt>
      <dd class="mt-1 font-serif text-3xl tabular-nums text-amber-200">{@value}</dd>
    </div>
    """
  end

  attr :status, :string, required: true

  defp status_badge(assigns) do
    ~H"""
    <span class={[
      "shrink-0 rounded-full px-2 py-0.5 text-[11px] font-medium",
      case @status do
        "accepted" -> "bg-emerald-50 text-emerald-700"
        "disputed" -> "bg-rose-50 text-rose-700"
        _ -> "bg-stone-100 text-stone-600"
      end
    ]}>
      {if @status == "submitted", do: "awaiting a 2nd reader", else: @status}
    </span>
    """
  end

  attr :cer, :any, required: true
  attr :n, :integer, required: true

  defp accuracy(assigns) do
    ~H"""
    <%= if @cer do %>
      <span title={"#{@n} test pages"}>{round(max(0.0, 1 - @cer) * 100)}%</span>
    <% else %>
      <span class="text-stone-300">—</span>
    <% end %>
    """
  end

  defp thumb(nil), do: nil
  defp thumb(service), do: service <> "/full/!96,96/0/default.jpg"

  defp pct(_, 0), do: 0
  defp pct(n, total), do: round(n * 100 / total)

  defp orphaned(%{pipelines: rows}),
    do: rows |> Enum.filter(&(&1.hosts == 0)) |> Enum.map(& &1.waiting) |> Enum.sum()

  # waiting work by where it can be read ("none" pages need no reader)
  defp demand_group(%{pipelines: rows}, :browser), do: Enum.filter(rows, & &1[:browser])

  defp demand_group(%{pipelines: rows}, :cli),
    do: Enum.reject(rows, &(&1[:browser] or &1.pipeline == "none"))

  defp runs_where("browser-" <> _), do: "(browser)"
  defp runs_where(_), do: "(command line)"

  defp model_name("browser-glm"), do: "GLM-OCR in a browser"
  defp model_name("browser-lighton1b"), do: "LightOn 1B in a browser"
  defp model_name("browser-lighton3-1b"), do: "LightOn 3 1B in a browser"
  defp model_name("browser-lighton3-4b"), do: "LightOn 3 4B in a browser"
  defp model_name("browser-chandra2"), do: "Chandra 2 in a browser"
  defp model_name("browser-nemotron"), do: "Nemotron Parse in a browser"
  defp model_name("browser-kraken-ppocr"), do: "Kraken (PP-OCRv6) in a browser"
  defp model_name("other model"), do: "another model"
  defp model_name(nil), do: "unknown model"
  defp model_name(p), do: p

  # institution domains from the client: strings, short, at most 32 (the
  # coordinator ignores ones it doesn't know)
  defp domains(list) when is_list(list) do
    list
    |> Enum.filter(&(is_binary(&1) and &1 != "" and byte_size(&1) <= 64))
    |> Enum.uniq()
    |> Enum.take(32)
  end

  defp domains(_), do: []

  # the choices: institutions with waiting pages, plus any this volunteer
  # chose earlier (so they can untick one whose pages ran out)
  defp institution_choices(waiting, chosen) do
    known = MapSet.new(waiting, & &1.domain)
    extra = for d <- chosen, not MapSet.member?(known, d), do: %{domain: d, name: d, waiting: 0}
    waiting ++ extra
  end

  @doc "How long to wait, in words (a rate limit's retry-after seconds)."
  def wait(secs) when secs < 90, do: "#{secs} seconds"
  def wait(secs), do: "#{div(secs + 59, 60)} minutes"

  defp ago(%NaiveDateTime{} = at) do
    s = NaiveDateTime.diff(NaiveDateTime.utc_now(), at)

    cond do
      s < 60 -> "just now"
      s < 3600 -> "#{div(s, 60)} min ago"
      s < 86_400 -> "#{div(s, 3600)} h ago"
      true -> "#{div(s, 86_400)} d ago"
    end
  end
end
