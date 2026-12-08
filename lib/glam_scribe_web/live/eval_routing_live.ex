defmodule GlamScribeWeb.EvalRoutingLive do
  @moduledoc """
  Review the eval-driven routing table (`GlamScribe.RoutingPolicy`): for each
  kind of page, what the router uses now (approved), what the evals propose,
  the evidence behind it and any reasons for caution. Approving records the
  choice in the database (`routing_approvals`), in force at once.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.RoutingPolicy
  alias GlamScribe.Accounts.Scope
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(:page_title, "Routing review") |> load()}
  end

  defp load(socket) do
    proposals = RoutingPolicy.propose()

    socket
    |> assign(:proposals, proposals)
    |> assign(:changed, Enum.count(proposals, & &1.changed?))
  end

  # approving is for admins (recorded under their email); viewing is public
  @impl true
  def handle_event(event, params, socket) do
    if UserAuth.admin?(socket),
      do: admin_event(event, params, socket),
      else: UserAuth.refuse(socket)
  end

  defp admin_event("approve", %{"cell" => id}, socket) do
    approved = RoutingPolicy.approve([id], approver(socket))
    {:noreply, socket |> put_flash(:info, approved_msg(approved)) |> load()}
  end

  defp admin_event("approve-all", _params, socket) do
    approved = RoutingPolicy.approve(:all, approver(socket))
    {:noreply, socket |> put_flash(:info, approved_msg(approved)) |> load()}
  end

  defp approver(socket), do: "web:" <> socket.assigns.current_scope.email

  defp approved_msg([]), do: "Nothing to approve."

  defp approved_msg(ids),
    do:
      "Approved: #{Enum.join(ids, ", ")}. The router uses #{if length(ids) == 1, do: "it", else: "them"} from now on."

  defp label(p), do: p |> GlamScribe.PipelineInfo.short() |> String.replace(" · browser", "")

  defp browser?(p), do: is_binary(p) and String.starts_with?(p, "browser-")

  defp read_label(nil), do: ""

  defp read_label(%{"dry" => false} = r), do: read_label(Map.delete(r, "dry")) <> " · no DRY"

  defp read_label(%{"max_new_tokens" => n} = r),
    do: read_label(Map.delete(r, "max_new_tokens")) <> " · ≤#{n} tok"

  defp read_label(%{"mode" => "regions", "max_side" => s}), do: "regions ≤#{s} px"
  defp read_label(%{"max_pixels" => px}), do: "page #{Float.round(px / 1_000_000, 1)} MP"
  defp read_label(%{"max_side" => s}), do: "page #{s} px"
  defp read_label(_), do: ""

  defp cand_label({p, read}),
    do:
      String.trim("#{label(p)} #{if browser?(p), do: "(browser, #{read_label(read)})", else: ""}")

  defp fmt(x), do: :erlang.float_to_binary(x / 1, decimals: 3)

  attr :pipeline, :string, required: true
  attr :read, :map, default: nil
  attr :cer, :any, default: nil

  defp choice(assigns) do
    ~H"""
    <span
      title={GlamScribe.PipelineInfo.tooltip(@pipeline)}
      class={[
        "inline-flex items-center gap-1 whitespace-nowrap rounded px-1.5 py-0.5 text-xs",
        if(browser?(@pipeline),
          do: "bg-amber-100 text-amber-900",
          else: "bg-stone-100 text-stone-700"
        )
      ]}
    >
      {label(@pipeline)}
      <span :if={browser?(@pipeline)} class="text-[10px] opacity-70">
        browser · {read_label(@read)}
      </span>
      <span :if={@cer} class="font-mono text-[10px] opacity-70">{fmt(@cer)}</span>
    </span>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:evals}>
      <div class="flex flex-col gap-4">
        <div class="flex flex-wrap items-baseline justify-between gap-2">
          <h1 class="text-lg font-semibold tracking-tight">
            Routing review
            <.link
              navigate={~p"/evals"}
              class="ml-3 text-sm font-normal text-stone-600 hover:underline"
            >
              ← evals
            </.link>
          </h1>
          <button
            :if={@changed > 0 and Scope.admin?(@current_scope)}
            id="approve-all"
            phx-click="approve-all"
            data-confirm={"Approve all #{@changed} proposed changes?"}
            class="rounded-lg bg-stone-900 px-3 py-1.5 text-sm font-semibold text-white transition hover:bg-stone-700"
          >
            Approve all {plural(@changed, "change")}
          </button>
          <.link navigate={~p"/models"} class="text-sm text-stone-600 hover:underline">
            What the models are →
          </.link>
        </div>
        <p class="max-w-3xl text-sm text-stone-600">
          For each kind of page, the accurate pick is the pipeline with the lowest character error
          rate on that kind's eval pages; volunteers get a browser model when one is within the bar
          (usually 0.01) of it. Only pipelines measured on every one of those pages compete.
          Nothing changes until a proposal is approved. Flags mark calls the evals can't settle yet.
        </p>

        <div class="relative overflow-x-auto rounded-lg border border-stone-200 bg-white shadow-sm">
          <table id="routing-review" class="w-full text-sm">
            <thead class="border-b border-stone-200 bg-stone-50 text-left text-[11px] uppercase tracking-wide text-stone-500">
              <tr>
                <th class="px-3 py-2 font-medium">Kind of page</th>
                <th class="px-3 py-2 font-medium">Approved (in use)</th>
                <th class="px-3 py-2 font-medium">Proposed by the evals</th>
                <th class="px-3 py-2 font-medium">Evidence (cer_w on these pages)</th>
                <th class="px-3 py-2"></th>
              </tr>
            </thead>
            <tbody class="divide-y divide-stone-100">
              <tr
                :for={p <- @proposals}
                id={"cell-#{p.cell.id}"}
                class={["align-top", p.changed? && "bg-amber-50/40"]}
              >
                <td class="px-3 py-2">
                  <div class="font-medium">{p.cell.title}</div>
                  <div class="mt-0.5 flex flex-wrap gap-1 text-[11px] text-stone-500">
                    <.link
                      :for={c <- p.cell.evidence}
                      navigate={~p"/evals/categories/#{c}"}
                      class="hover:underline"
                    >
                      {String.replace(c, "_", " ")}
                    </.link>
                    <span :if={p.pages > 0}>· {p.pages} pages</span>
                    <span :if={p.cell.bar != 0.01}>· bar {p.cell.bar}</span>
                  </div>
                </td>
                <td class="px-3 py-2">
                  <div class="flex flex-col gap-1">
                    <span class="text-[11px] text-stone-400">accurate</span>
                    <.choice pipeline={p.approved["accurate"]} read={p.approved["accurate_read"]} />
                    <span class="text-[11px] text-stone-400">volunteers</span>
                    <.choice pipeline={p.approved["volunteer"]} read={p.approved["read"]} />
                  </div>
                </td>
                <td class="px-3 py-2">
                  <%= if p.proposed do %>
                    <div class="flex flex-col gap-1">
                      <span class="text-[11px] text-stone-400">accurate</span>
                      <.choice
                        pipeline={p.proposed["accurate"]}
                        read={p.proposed["accurate_read"]}
                        cer={p.proposed["accurate_cer_w"]}
                      />
                      <span class="text-[11px] text-stone-400">volunteers</span>
                      <.choice
                        pipeline={p.proposed["volunteer"]}
                        read={p.proposed["read"]}
                        cer={p.proposed["volunteer_cer_w"]}
                      />
                    </div>
                  <% else %>
                    <span class="text-xs text-stone-400">no proposal</span>
                  <% end %>
                  <ul :if={p.flags != []} class="mt-1.5 space-y-0.5">
                    <li
                      :for={f <- p.flags}
                      class="flex items-start gap-1 text-[11px] text-amber-800"
                    >
                      <.icon name="hero-exclamation-triangle-mini" class="mt-px size-3.5 shrink-0" />
                      {f}
                    </li>
                  </ul>
                </td>
                <td class="px-3 py-2 text-xs">
                  <ol class="space-y-0.5">
                    <li
                      :for={r <- Enum.take(p.native, 3) ++ Enum.take(p.browser, 3)}
                      class="flex justify-between gap-3"
                    >
                      <span
                        class={browser?(elem(r.candidate, 0)) && "text-amber-900"}
                        title={GlamScribe.PipelineInfo.tooltip(elem(r.candidate, 0))}
                      >
                        {cand_label(r.candidate)}
                      </span>
                      <span class="font-mono text-stone-500">{fmt(r.cer_w)}</span>
                    </li>
                  </ol>
                </td>
                <td class="px-3 py-2 text-right">
                  <button
                    :if={p.changed? and Scope.admin?(@current_scope)}
                    id={"approve-#{p.cell.id}"}
                    phx-click="approve"
                    phx-value-cell={p.cell.id}
                    class="rounded-md border border-stone-300 px-2 py-1 text-xs font-semibold transition hover:bg-stone-100"
                  >
                    Approve
                  </button>
                  <span
                    :if={p.changed? and not Scope.admin?(@current_scope)}
                    class="text-[11px] text-amber-700"
                  >
                    proposed
                  </span>
                  <span :if={!p.changed? and p.proposed} class="text-[11px] text-emerald-700">
                    agrees
                  </span>
                </td>
              </tr>
            </tbody>
          </table>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
