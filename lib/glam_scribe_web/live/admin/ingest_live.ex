defmodule GlamScribeWeb.Admin.IngestLive do
  @moduledoc """
  The admin landing page (`/admin`): ingest an item from a IIIF manifest
  (with an optional browser pipeline), issue trusted tokens, moderate
  volunteers (suspend an account, roll back everything a worker
  contributed), and links to the operator dashboards.

  Admins only: the route is behind `UserAuth.require_admin/2` and the
  `:require_admin` on_mount hook, and every event checks again.
  """
  use GlamScribeWeb, :live_view

  on_mount {GlamScribeWeb.UserAuth, :require_admin}

  alias GlamScribe.{Library, Models, Volunteer}
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Admin")
     |> assign(:form, blank_ingest_form())
     |> assign(:ingesting, nil)
     |> assign(:pipeline_options, pipeline_options())
     |> assign(:token_form, to_form(%{"name" => ""}, as: :cli_token))
     |> assign(:new_token, nil)
     |> assign(:volunteer_query, "")
     |> assign(:volunteer_form, to_form(%{"q" => ""}, as: :volunteers))
     |> stream_configure(:volunteers, dom_id: &"volunteer-#{&1.account.id}")
     |> load_tokens()
     |> load_volunteers()}
  end

  defp blank_ingest_form, do: to_form(%{"input" => "", "pipeline" => "auto"}, as: :ingest)

  defp pipeline_options do
    [
      {"auto (router decides)", "auto"}
      | Models.browser_pipelines() |> Enum.sort() |> Enum.map(&{&1, &1})
    ]
  end

  defp load_tokens(socket) do
    accounts = Volunteer.list_cli_accounts()

    socket
    |> assign(:token_count, length(accounts))
    |> stream(:cli_accounts, accounts, reset: true)
  end

  defp load_volunteers(socket) do
    rows = Volunteer.list_accounts(socket.assigns.volunteer_query)

    socket
    |> assign(:volunteer_count, length(rows))
    |> stream(:volunteers, rows, reset: true)
  end

  @impl true
  def handle_event(event, params, socket) do
    if UserAuth.admin?(socket),
      do: admin_event(event, params, socket),
      else: UserAuth.refuse(socket)
  end

  # --- ingest -----------------------------------------------------------------

  defp admin_event("validate", %{"ingest" => params}, socket) do
    {:noreply, assign(socket, :form, to_form(params, as: :ingest))}
  end

  defp admin_event("ingest", %{"ingest" => %{"input" => input} = params}, socket) do
    input = String.trim(input)

    if input == "" do
      {:noreply,
       assign(
         socket,
         :form,
         to_form(params,
           as: :ingest,
           errors: [input: {"Enter a IIIF manifest or collection URL.", []}]
         )
       )}
    else
      pipeline = if params["pipeline"] in [nil, "", "auto"], do: nil, else: params["pipeline"]

      if pipeline && pipeline not in Models.browser_pipelines() do
        {:noreply, put_flash(socket, :error, "Unknown pipeline #{pipeline}.")}
      else
        {:noreply,
         socket
         |> assign(:ingesting, input)
         |> start_async(:ingest, fn -> safe_ingest(input, pipeline) end)}
      end
    end
  end

  # --- command-line worker tokens ----------------------------------------------

  defp admin_event("issue_token", %{"cli_token" => %{"name" => name}}, socket) do
    case Volunteer.issue_cli_token(name, socket.assigns.current_scope.email) do
      {:ok, account, token} ->
        {:noreply,
         socket
         |> assign(:new_token, %{name: account.name, token: token})
         |> assign(:token_form, to_form(%{"name" => ""}, as: :cli_token))
         |> load_tokens()}

      {:error, cs} ->
        {:noreply, assign(socket, :token_form, to_form(cs, as: :cli_token, action: :insert))}
    end
  end

  defp admin_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, :new_token, nil)}

  defp admin_event("revoke_token", %{"id" => id}, socket) do
    case Integer.parse(to_string(id)) do
      {id, ""} ->
        case Volunteer.revoke_cli_token(id) do
          {:ok, a} ->
            {:noreply, socket |> put_flash(:info, "Revoked #{a.name}'s token.") |> load_tokens()}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "No such token.")}
        end

      _ ->
        {:noreply, put_flash(socket, :error, "No such token.")}
    end
  end

  # --- volunteer moderation -----------------------------------------------------

  defp admin_event("search_volunteers", %{"volunteers" => %{"q" => q}}, socket) do
    q = q |> to_string() |> String.slice(0, 40)

    {:noreply,
     socket
     |> assign(:volunteer_query, q)
     |> assign(:volunteer_form, to_form(%{"q" => q}, as: :volunteers))
     |> load_volunteers()}
  end

  defp admin_event("suspend_volunteer", %{"id" => id}, socket) do
    with_account(socket, id, fn a ->
      {:ok, _} = Volunteer.suspend_account(a.id, socket.assigns.current_scope.email)
      "Suspended #{a.name}: their token no longer works."
    end)
  end

  defp admin_event("unsuspend_volunteer", %{"id" => id}, socket) do
    with_account(socket, id, fn a ->
      {:ok, _} = Volunteer.unsuspend_account(a.id)
      "#{a.name} may contribute again."
    end)
  end

  defp admin_event("rollback_volunteer", %{"id" => id}, socket) do
    with_account(socket, id, fn a ->
      {:ok, r} = Volunteer.rollback_worker(a.name)

      "Rolled back #{a.name}: #{r.readings} readings rejected, #{r.pages} pages re-settled, " <>
        "#{r.routes} routes undone."
    end)
  end

  defp with_account(socket, id, fun) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %Volunteer.Account{} = a <- GlamScribe.Repo.get(Volunteer.Account, id) do
      msg = fun.(a)
      {:noreply, socket |> put_flash(:info, msg) |> load_volunteers()}
    else
      _ -> {:noreply, put_flash(socket, :error, "No such volunteer.")}
    end
  end

  defp safe_ingest(input, pipeline) do
    Library.ingest_all(input, pipeline: pipeline)
  rescue
    e in ArgumentError -> {:error, Exception.message(e)}
  end

  @impl true
  def handle_async(:ingest, {:ok, {:ok, items}}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> assign(:form, blank_ingest_form())
     |> put_flash(:info, ingested_message(items))}
  end

  def handle_async(:ingest, {:ok, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> put_flash(:error, "Ingest failed: #{format_error(reason)}.")}
  end

  def handle_async(:ingest, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:ingesting, nil)
     |> put_flash(:error, "Ingest crashed: #{inspect(reason) |> String.slice(0, 200)}.")}
  end

  defp ingested_message([item]),
    do:
      "Added “#{item.label || "Untitled"}”: #{plural(item.page_count, "page")} waiting for volunteers."

  defp ingested_message(items) do
    pages = items |> Enum.map(& &1.page_count) |> Enum.sum()

    "Added #{plural(length(items), "item")} (#{Enum.map_join(items, "; ", &(&1.label || "Untitled"))}): " <>
      "#{plural(pages, "page")} waiting for volunteers."
  end

  defp format_error(msg) when is_binary(msg), do: msg
  defp format_error(:not_a_manifest), do: "that isn't a IIIF manifest"

  defp format_error({:volume, url, reason}),
    do: "item #{url}: #{format_error(reason)}"

  defp format_error({:http, status}), do: "manifest request returned HTTP #{status}"
  defp format_error(other), do: inspect(other) |> String.slice(0, 200)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:admin}>
      <div class="grid grid-cols-[minmax(0,1fr)] gap-6 lg:grid-cols-[12rem_minmax(0,1fr)]">
        <nav id="admin-nav" class="flex flex-row flex-wrap gap-1 text-sm lg:flex-col">
          <p class="hidden px-2 pb-1 text-[11px] font-semibold uppercase tracking-wide text-stone-400 lg:block">
            Admin
          </p>
          <.admin_link navigate={~p"/admin"} icon="hero-arrow-down-tray" active>
            Ingest &amp; tokens
          </.admin_link>
          <.admin_link navigate={~p"/admin/collections"} icon="hero-rectangle-stack">
            Collections
          </.admin_link>
          <.admin_link navigate={~p"/admin/requests"} icon="hero-inbox-arrow-down">
            Requests
          </.admin_link>
          <.admin_link navigate={~p"/evals/queue"} icon="hero-queue-list">Eval queue</.admin_link>
          <.admin_link navigate={~p"/evals/routing"} icon="hero-arrows-right-left">
            Routing review
          </.admin_link>
          <.admin_link href="/oban" icon="hero-cog-6-tooth">Oban jobs</.admin_link>
          <.admin_link href="/dev/dashboard" icon="hero-chart-pie">LiveDashboard</.admin_link>
        </nav>

        <div class="flex min-w-0 flex-col gap-6">
          <section
            id="ingest"
            class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
          >
            <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
              <.icon name="hero-arrow-down-tray" class="size-4" /> Ingest an item
            </h2>
            <p class="mb-3 text-xs text-stone-500">
              Pages are offered to volunteers (see Contribute) once the manifest is read.
              Ingesting from a new institution's website also approves that institution for
              public requests (see Requests).
            </p>
            <.form
              for={@form}
              id="ingest-form"
              phx-change="validate"
              phx-submit="ingest"
              class="flex flex-wrap items-start gap-3"
            >
              <div class="min-w-72 flex-1">
                <.input
                  field={@form[:input]}
                  type="text"
                  placeholder="IIIF manifest or collection URL"
                  autocomplete="off"
                  class="w-full rounded-md border border-stone-300 bg-white px-3 py-1.5 text-sm shadow-xs placeholder:text-stone-400 focus:border-stone-500 focus:outline-none focus:ring-2 focus:ring-stone-200"
                />
              </div>
              <div class="w-56">
                <.input
                  field={@form[:pipeline]}
                  type="select"
                  options={@pipeline_options}
                  class="w-full rounded-md border border-stone-300 bg-white px-2 py-1.5 text-sm shadow-xs focus:border-stone-500 focus:outline-none"
                />
              </div>
              <div class="fieldset mb-2">
                <button
                  type="submit"
                  id="ingest-submit"
                  disabled={@ingesting != nil}
                  class="inline-flex items-center gap-1.5 rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700 disabled:cursor-wait disabled:opacity-60"
                >
                  <.icon
                    name={if(@ingesting, do: "hero-arrow-path", else: "hero-plus")}
                    class={["size-4", @ingesting && "animate-spin"]}
                  />
                  {if @ingesting, do: "Fetching manifest…", else: "Ingest & queue OCR"}
                </button>
              </div>
            </.form>
          </section>

          <section
            id="cli-tokens"
            class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
          >
            <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
              <.icon name="hero-key" class="size-4" /> Trusted tokens
            </h2>
            <p class="mb-3 max-w-2xl text-xs text-stone-500">
              Browser volunteers make their own tokens on Contribute. A token issued here is
              trusted: higher lease limits, its "no text on this page" calls stand without a
              second sorter, and it may request more manifests an hour.
            </p>

            <div
              :if={@new_token}
              id="new-cli-token"
              class="mb-4 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm"
            >
              <p class="font-medium text-amber-900">Token for {@new_token.name}</p>
              <p class="mt-1 text-amber-800">Copy it now; it isn't shown again.</p>
              <code
                id="new-cli-token-value"
                class="mt-2 block break-all rounded bg-white px-2 py-1 font-mono text-xs"
              >
                {@new_token.token}
              </code>
              <pre class="mt-2 relative overflow-x-auto rounded bg-stone-900 p-2 text-xs text-stone-100"><code phx-no-curly-interpolation>OCR_RUNTIME=gguf mix ocr.volunteer --server <%= GlamScribeWeb.Endpoint.url() %> --token THE_TOKEN</code></pre>
              <button
                id="dismiss-cli-token"
                phx-click="dismiss_token"
                class="mt-2 text-xs text-amber-700 underline"
              >
                I've copied it
              </button>
            </div>

            <.form
              for={@token_form}
              id="cli-token-form"
              phx-submit="issue_token"
              class="flex items-start gap-2"
            >
              <div class="w-72">
                <.input
                  field={@token_form[:name]}
                  placeholder="Volunteer name (shown on the leaderboard)"
                />
              </div>
              <button
                id="issue-cli-token"
                type="submit"
                class="mt-1 inline-flex items-center gap-1.5 rounded-md bg-stone-900 px-3 py-1.5 text-sm font-medium text-white shadow-sm transition hover:bg-stone-700"
              >
                <.icon name="hero-key" class="size-4" /> Issue token
              </button>
            </.form>

            <div class="relative overflow-x-auto mt-4">
              <table class="w-full text-sm">
                <thead class="border-b border-stone-200 text-left text-[11px] uppercase tracking-wide text-stone-500">
                  <tr>
                    <th class="py-1.5 font-medium">Worker</th>
                    <th class="py-1.5 font-medium">Issued by</th>
                    <th class="py-1.5 font-medium">Issued</th>
                    <th class="py-1.5"></th>
                  </tr>
                </thead>
                <tbody id="cli-accounts" phx-update="stream" class="divide-y divide-stone-100">
                  <tr id="cli-accounts-empty" class="hidden only:table-row">
                    <td colspan="4" class="py-4 text-center text-xs text-stone-400">
                      No command-line tokens issued yet.
                    </td>
                  </tr>
                  <tr :for={{dom_id, a} <- @streams.cli_accounts} id={dom_id}>
                    <td class="py-1.5 font-medium">{a.name}</td>
                    <td class="py-1.5 text-xs text-stone-500">{a.issued_by}</td>
                    <td class="py-1.5 text-xs tabular-nums text-stone-500">{date(a.inserted_at)}</td>
                    <td class="py-1.5 text-right">
                      <button
                        id={"revoke-#{a.id}"}
                        phx-click="revoke_token"
                        phx-value-id={a.id}
                        data-confirm={"Revoke #{a.name}'s token? Their worker stops getting pages."}
                        class="text-xs text-red-700 transition hover:underline"
                      >
                        revoke
                      </button>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>

          <section
            id="volunteers"
            class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
          >
            <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
              <.icon name="hero-user-group" class="size-4" /> Volunteers
            </h2>
            <p class="mb-3 max-w-2xl text-xs text-stone-500">
              Self-registered volunteers whose hidden gold pages come back badly wrong are
              suspended and rolled back automatically (the reason starts with "auto:").
              A suspended account's token is refused at once. Rolling back rejects every live
              reading the worker made and settles their pages again from the remaining readings
              (pages without enough agreeing readings go back to volunteers, text cleared); pages
              they routed are sorted again.
            </p>

            <.form
              for={@volunteer_form}
              id="volunteer-search"
              phx-change="search_volunteers"
              phx-submit="search_volunteers"
              class="mb-3 w-72"
            >
              <.input
                field={@volunteer_form[:q]}
                type="search"
                placeholder="Find a volunteer by name"
                autocomplete="off"
                phx-debounce="300"
              />
            </.form>

            <div class="relative overflow-x-auto">
              <table class="w-full text-sm">
                <thead class="border-b border-stone-200 text-left text-[11px] uppercase tracking-wide text-stone-500">
                  <tr>
                    <th class="py-1.5 font-medium">Worker</th>
                    <th class="py-1.5 font-medium">Token</th>
                    <th class="py-1.5 text-right font-medium">Live readings</th>
                    <th class="py-1.5 font-medium">Joined</th>
                    <th class="py-1.5"></th>
                  </tr>
                </thead>
                <tbody id="volunteer-rows" phx-update="stream" class="divide-y divide-stone-100">
                  <tr id="volunteers-empty" class="hidden only:table-row">
                    <td colspan="5" class="py-4 text-center text-xs text-stone-400">
                      No volunteers found.
                    </td>
                  </tr>
                  <tr
                    :for={{dom_id, %{account: a, readings: n}} <- @streams.volunteers}
                    id={dom_id}
                    class={["transition-colors", a.suspended_at && "bg-red-50/60"]}
                  >
                    <td class="py-1.5 font-medium">
                      <.link
                        navigate={~p"/admin/volunteers/#{a.id}"}
                        id={"volunteer-link-#{a.id}"}
                        class="underline-offset-2 transition hover:underline"
                      >
                        {a.name}
                      </.link>
                      <span
                        :if={a.suspended_at}
                        id={"suspended-#{a.id}"}
                        title={"by #{a.suspended_by}"}
                        class="ml-1 rounded bg-red-100 px-1.5 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-red-700"
                      >
                        suspended
                      </span>
                    </td>
                    <td class="py-1.5 text-xs text-stone-500">
                      {if a.admin_issued, do: "command line", else: "browser"}
                    </td>
                    <td class="py-1.5 text-right text-xs tabular-nums text-stone-600">{n}</td>
                    <td class="py-1.5 text-xs tabular-nums text-stone-500">{date(a.inserted_at)}</td>
                    <td class="space-x-3 py-1.5 text-right">
                      <button
                        :if={is_nil(a.suspended_at)}
                        id={"suspend-#{a.id}"}
                        phx-click="suspend_volunteer"
                        phx-value-id={a.id}
                        data-confirm={"Suspend #{a.name}? Their token stops working."}
                        class="text-xs text-red-700 transition hover:underline"
                      >
                        suspend
                      </button>
                      <button
                        :if={a.suspended_at}
                        id={"unsuspend-#{a.id}"}
                        phx-click="unsuspend_volunteer"
                        phx-value-id={a.id}
                        class="text-xs text-stone-700 transition hover:underline"
                      >
                        unsuspend
                      </button>
                      <button
                        id={"rollback-#{a.id}"}
                        phx-click="rollback_volunteer"
                        phx-value-id={a.id}
                        data-confirm={"Roll back all of #{a.name}'s readings and routes? This can't be undone."}
                        class="text-xs text-red-700 transition hover:underline"
                      >
                        roll back
                      </button>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end

  attr :navigate, :string, default: nil
  attr :href, :string, default: nil
  attr :icon, :string, required: true
  attr :active, :boolean, default: false
  slot :inner_block, required: true

  defp admin_link(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      href={@href}
      class={[
        "flex items-center gap-2 rounded px-2 py-1.5 transition-colors",
        if(@active,
          do: "bg-stone-900 text-white",
          else: "text-stone-600 hover:bg-stone-100 hover:text-stone-900"
        )
      ]}
    >
      <.icon name={@icon} class="size-4" />
      {render_slot(@inner_block)}
    </.link>
    """
  end
end
