defmodule GlamScribeWeb.Admin.VolunteerLive do
  @moduledoc """
  Admin (`/admin/volunteers/:id`): what one volunteer has submitted, to see
  why they were suspended or whether they should be. Their account (and
  the reason it was suspended), how many readings of each status, their
  hidden gold pages' mean error rate (`Volunteer.auto_flag/1` suspends a
  self-registered volunteer above `Volunteer.flag_cer/0`), and their
  readings newest first, each with its page, model and device, the start
  of its text and, on a gold page, the start of the known answer beside it.
  `?status=` shows one status only.

  Admins only: the route is behind `UserAuth.require_admin/2` and the
  `:require_admin` on_mount hook. It changes nothing; suspending and
  rolling back are on `/admin`.
  """
  use GlamScribeWeb, :live_view

  on_mount {GlamScribeWeb.UserAuth, :require_admin}

  alias GlamScribe.Volunteer

  @statuses ~w(accepted submitted disputed gold superseded rejected)

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Integer.parse(id) do
      {n, ""} -> mount_account(Volunteer.get_account(n), socket)
      _ -> mount_account(nil, socket)
    end
  end

  defp mount_account(nil, socket) do
    {:ok,
     socket
     |> put_flash(:error, "No such volunteer.")
     |> push_navigate(to: ~p"/admin")}
  end

  defp mount_account(account, socket) do
    {:ok,
     socket
     |> assign(:page_title, account.name)
     |> assign(:account, account)
     |> assign(:summary, Volunteer.worker_summary(account.name))
     |> assign(:flag_cer, Volunteer.flag_cer())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] in @statuses, do: params["status"]
    readings = Volunteer.worker_readings(socket.assigns.account.name, status: status)

    {:noreply,
     socket
     |> assign(:status, status)
     |> assign(:shown, length(readings))
     |> stream(:readings, readings, reset: true)}
  end

  defp model(prov) do
    prov = prov || %{}
    [prov["model"], prov["device"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")
  end

  defp moment(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M UTC")

  defp status_style("accepted"), do: "bg-emerald-50 text-emerald-700"
  defp status_style("gold"), do: "bg-amber-50 text-amber-800"
  defp status_style("rejected"), do: "bg-red-50 text-red-700"
  defp status_style("disputed"), do: "bg-orange-50 text-orange-700"
  defp status_style(_), do: "bg-stone-100 text-stone-600"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :statuses, @statuses)

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:admin}>
      <:crumbs>
        <.link navigate={~p"/admin"} class="font-medium text-stone-700 hover:text-stone-900">
          Admin
        </.link>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-stone-300" />
        <span class="font-medium text-stone-900">{@account.name}</span>
      </:crumbs>
      <div class="flex flex-col gap-6">
        <section
          id="volunteer-account"
          class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
        >
          <h1 class="flex items-center gap-2 text-lg font-semibold text-stone-900">
            {@account.name}
            <span
              :if={@account.suspended_at}
              id="volunteer-suspended"
              class="rounded bg-red-100 px-1.5 py-0.5 text-[10px] font-semibold uppercase tracking-wide text-red-700"
            >
              suspended
            </span>
          </h1>
          <p class="mt-1 text-xs text-stone-500">
            {if @account.admin_issued,
              do: "Command-line token issued by #{@account.issued_by}",
              else: "Self-registered in a browser"} · joined {date(@account.inserted_at)}
          </p>
          <p
            :if={@account.suspended_at}
            id="volunteer-suspension"
            class="mt-3 rounded border border-red-200 bg-red-50/60 px-3 py-2 text-sm text-red-800"
          >
            Suspended {moment(@account.suspended_at)} by
            <span class="font-medium">{@account.suspended_by}</span>
          </p>

          <dl class="mt-4 grid grid-cols-2 gap-3 sm:grid-cols-4">
            <div id="volunteer-gold" class="rounded border border-stone-200 px-3 py-2">
              <dt class="text-[11px] uppercase tracking-wide text-stone-500">Gold pages</dt>
              <dd class="mt-0.5 text-sm tabular-nums text-stone-900">
                {@summary.gold.gold_pages}
                <span
                  :if={@summary.gold.mean_cer}
                  class="ml-1 rounded px-1 text-xs"
                  style={cer_style(@summary.gold.mean_cer)}
                  title={"suspended automatically above #{num(@flag_cer, 2)}"}
                >
                  mean CER {num(@summary.gold.mean_cer, 3)}
                </span>
              </dd>
            </div>
            <div
              :for={s <- ~w(accepted rejected superseded)}
              id={"volunteer-count-#{s}"}
              class="rounded border border-stone-200 px-3 py-2"
            >
              <dt class="text-[11px] uppercase tracking-wide text-stone-500">{s}</dt>
              <dd class="mt-0.5 text-sm tabular-nums text-stone-900">
                {Map.get(@summary.by_status, s, 0)}
              </dd>
            </div>
          </dl>
        </section>

        <section
          id="volunteer-readings"
          class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
        >
          <div class="mb-3 flex flex-wrap items-center gap-1.5 text-xs">
            <h2 class="mr-2 text-sm font-semibold text-stone-700">Readings</h2>
            <.link
              id="status-all"
              patch={~p"/admin/volunteers/#{@account.id}"}
              class={[
                "rounded px-2 py-0.5 transition-colors",
                if(is_nil(@status),
                  do: "bg-stone-900 text-white",
                  else: "text-stone-600 hover:bg-stone-100"
                )
              ]}
            >
              all
            </.link>
            <.link
              :for={s <- @statuses}
              id={"status-#{s}"}
              patch={~p"/admin/volunteers/#{@account.id}?status=#{s}"}
              class={[
                "rounded px-2 py-0.5 transition-colors",
                if(@status == s,
                  do: "bg-stone-900 text-white",
                  else: "text-stone-600 hover:bg-stone-100"
                )
              ]}
            >
              {s} <span class="tabular-nums opacity-60">{Map.get(@summary.by_status, s, 0)}</span>
            </.link>
            <span class="ml-auto text-stone-400">newest {@shown} shown</span>
          </div>

          <ol id="reading-rows" phx-update="stream" class="divide-y divide-stone-100">
            <li id="readings-empty" class="hidden py-6 text-center text-xs text-stone-400 only:block">
              No readings.
            </li>
            <li :for={{dom_id, r} <- @streams.readings} id={dom_id} class="py-3">
              <div class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-stone-500">
                <span class={["rounded px-1.5 py-0.5 font-medium", status_style(r.status)]}>
                  {r.status}
                </span>
                <span class="tabular-nums">{date(r.inserted_at)}</span>
                <%= if r.gold do %>
                  <span class="text-stone-600">gold page {r.page_id}</span>
                <% else %>
                  <.link
                    navigate={~p"/items/#{r.item_id}?page=#{r.canvas_index + 1}"}
                    class="text-stone-700 underline-offset-2 hover:underline"
                  >
                    {r.item_id} p. {r.canvas_index + 1}
                  </.link>
                <% end %>
                <span>{r.pipeline}</span>
                <span :if={model(r.provenance) != ""} class="text-stone-400">
                  {model(r.provenance)}
                </span>
                <span
                  :if={r.agreement_cer}
                  class="rounded px-1 tabular-nums"
                  style={cer_style(r.agreement_cer)}
                >
                  CER {num(r.agreement_cer, 3)}
                </span>
                <span class="ml-auto tabular-nums text-stone-400">
                  {r.text_length} chars
                </span>
              </div>
              <div class={["mt-2 grid gap-2", r.gold && "md:grid-cols-2"]}>
                <pre class="max-h-48 overflow-auto whitespace-pre-wrap rounded bg-stone-50 p-2 font-mono text-xs text-stone-800">{if r.text in [nil, ""], do: "(no text)", else: r.text}</pre>
                <div :if={r.gold}>
                  <div class="mb-1 text-[11px] uppercase tracking-wide text-amber-700">
                    known answer
                  </div>
                  <pre class="max-h-48 overflow-auto whitespace-pre-wrap rounded bg-amber-50/60 p-2 font-mono text-xs text-stone-800">{r.gold}</pre>
                </div>
              </div>
            </li>
          </ol>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
