defmodule GlamScribeWeb.Admin.RequestsLive do
  @moduledoc """
  Admin (`/admin/requests`): the public's manifest requests and the
  institutions they come from (`GlamScribe.Institutions`,
  `GlamScribe.ManifestRequests`).

    * Domains waiting for a decision, with their pending request count and
      a few of the requested URLs: approve (its pending requests are
      enqueued for ingest) or reject (they are rejected).
    * Recent requests: reject a single pending one, retry a failed one; a
      collection's members aren't listed one by one, only counted, and
      its failed ones can be retried together.
    * Every institution: rename (its display name in the library and on
      the contribute page).

  Admins only: the route is behind `UserAuth.require_admin/2` and the
  `:require_admin` on_mount hook, and every event checks again.
  """
  use GlamScribeWeb, :live_view

  on_mount {GlamScribeWeb.UserAuth, :require_admin}

  alias GlamScribe.{Institutions, ManifestRequests}
  alias GlamScribeWeb.UserAuth

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, "Requests")
     |> assign(:editing_id, nil)
     |> assign(:rename_form, nil)
     |> stream_configure(:pending_domains, dom_id: &"domain-#{&1.institution.id}")
     |> stream_configure(:institutions, dom_id: &"institution-#{&1.institution.id}")
     |> load()}
  end

  defp load(socket) do
    pending = Institutions.list_pending()
    institutions = Institutions.list_all()
    requests = ManifestRequests.list_recent()

    socket
    |> assign(:pending_count, length(pending))
    |> assign(:request_count, length(requests))
    |> assign(:member_counts, ManifestRequests.child_counts(Enum.map(requests, & &1.id)))
    |> stream(:pending_domains, pending, reset: true)
    |> stream(:institutions, institutions, reset: true)
    |> stream(:requests, requests, reset: true)
  end

  @impl true
  def handle_event(event, params, socket) do
    if UserAuth.admin?(socket),
      do: admin_event(event, params, socket),
      else: UserAuth.refuse(socket)
  end

  defp admin_event("approve", %{"id" => id}, socket) do
    with_institution(socket, id, fn inst ->
      {:ok, _} = Institutions.approve(inst, admin(socket))
      "Approved #{inst.domain}. Its waiting requests are being fetched."
    end)
  end

  defp admin_event("reject_domain", %{"id" => id}, socket) do
    with_institution(socket, id, fn inst ->
      {:ok, _} = Institutions.reject(inst, admin(socket))
      "Rejected #{inst.domain} and its waiting requests."
    end)
  end

  defp admin_event("reject_request", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %{} = req <- ManifestRequests.get(id),
         {:ok, _} <- ManifestRequests.reject(req, admin(socket)) do
      {:noreply, socket |> put_flash(:info, "Rejected the request for #{req.url}.") |> load()}
    else
      {:error, {:not_pending, status}} ->
        {:noreply, put_flash(socket, :error, "That request is already #{status}.")}

      _ ->
        {:noreply, put_flash(socket, :error, "No such request.")}
    end
  end

  # a failed request (a library that kept refusing, say), fetched again
  defp admin_event("retry_request", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %{} = req <- ManifestRequests.get(id),
         {:ok, _} <- ManifestRequests.retry(req) do
      {:noreply, socket |> put_flash(:info, "Trying #{req.url} again.") |> load()}
    else
      {:error, {:not_failed, status}} ->
        {:noreply, put_flash(socket, :error, "That request is #{status}, not failed.")}

      _ ->
        {:noreply, put_flash(socket, :error, "No such request.")}
    end
  end

  defp admin_event("retry_members", %{"id" => id}, socket) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %{status: "collection"} = req <- ManifestRequests.get(id) do
      {:ok, n} = ManifestRequests.retry_failed_children(req)
      {:noreply, socket |> put_flash(:info, "Trying #{n} of its items again.") |> load()}
    else
      _ -> {:noreply, put_flash(socket, :error, "No such collection request.")}
    end
  end

  defp admin_event("edit_name", %{"id" => id}, socket) do
    with_institution(socket, id, fn inst ->
      socket
      |> assign(:editing_id, inst.id)
      |> assign(:rename_form, to_form(%{"name" => inst.name}, as: :institution))
    end)
  end

  defp admin_event("cancel_edit", _params, socket),
    do: {:noreply, socket |> assign(editing_id: nil, rename_form: nil) |> load()}

  defp admin_event("rename", %{"institution" => %{"name" => name}}, socket) do
    with_institution(socket, socket.assigns.editing_id, fn inst ->
      case Institutions.rename(inst, name) do
        {:ok, inst} ->
          {:message, "#{inst.domain} is now shown as “#{inst.name}”."}

        {:error, cs} ->
          assign(socket, :rename_form, to_form(cs, as: :institution, action: :update))
      end
    end)
  end

  # `fun` returns a flash message (or `{:message, msg}`, which also ends
  # editing), or a socket to show as is
  defp with_institution(socket, id, fun) do
    with {id, ""} <- Integer.parse(to_string(id)),
         %{} = inst <- GlamScribe.Repo.get(GlamScribe.Library.Institution, id) do
      case fun.(inst) do
        %Phoenix.LiveView.Socket{} = socket ->
          {:noreply, load(socket)}

        {:message, msg} ->
          {:noreply,
           socket |> assign(editing_id: nil, rename_form: nil) |> put_flash(:info, msg) |> load()}

        msg ->
          {:noreply, socket |> put_flash(:info, msg) |> load()}
      end
    else
      _ -> {:noreply, put_flash(socket, :error, "No such institution.")}
    end
  end

  defp admin(socket), do: socket.assigns.current_scope.email

  # ---- render ---------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:admin}>
      <:crumbs>
        <.link navigate={~p"/admin"} class="font-medium text-stone-700 hover:text-stone-900">
          Admin
        </.link>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-stone-300" />
        <span class="font-medium text-stone-900">Requests &amp; institutions</span>
      </:crumbs>
      <div class="flex flex-col gap-6">
        <section
          id="pending-domains-section"
          class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
        >
          <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
            <.icon name="hero-inbox-arrow-down" class="size-4" /> Institutions waiting for approval
            <span class="rounded-full bg-amber-100 px-2 text-[11px] tabular-nums text-amber-900">
              {@pending_count}
            </span>
          </h2>
          <p class="mb-3 max-w-2xl text-xs text-stone-600">
            Nothing is fetched from a requested link until its domain is approved. Approving
            fetches every waiting request for the domain and adds the items to the queue;
            rejecting turns them all down. Ingesting a manifest yourself on the Ingest page also
            approves its domain.
          </p>
          <ul id="pending-domains" phx-update="stream" class="divide-y divide-stone-100">
            <li
              id="pending-domains-empty"
              class="hidden py-4 text-center text-xs text-stone-500 only:block"
            >
              No institutions are waiting.
            </li>
            <li
              :for={
                {dom_id, %{institution: inst, pending: n, sample_urls: urls}} <-
                  @streams.pending_domains
              }
              id={dom_id}
              class="flex flex-wrap items-start justify-between gap-3 py-3"
            >
              <div class="min-w-0">
                <p class="font-medium text-stone-900">
                  {inst.domain}
                  <span class="ml-1 text-xs font-normal text-stone-600">
                    {n} {if n == 1, do: "request", else: "requests"}
                  </span>
                </p>
                <ul class="mt-1 space-y-0.5 text-xs text-stone-600">
                  <li :for={u <- urls} class="truncate font-mono">{u}</li>
                </ul>
              </div>
              <div class="flex shrink-0 gap-2">
                <button
                  id={"approve-#{inst.id}"}
                  phx-click="approve"
                  phx-value-id={inst.id}
                  data-confirm={"Approve #{inst.domain}? Its #{n} waiting requests will be fetched."}
                  class="inline-flex items-center gap-1 rounded-md bg-emerald-700 px-2.5 py-1 text-xs font-medium text-white shadow-sm transition hover:bg-emerald-800"
                >
                  <.icon name="hero-check-mini" class="size-4" /> Approve
                </button>
                <button
                  id={"reject-domain-#{inst.id}"}
                  phx-click="reject_domain"
                  phx-value-id={inst.id}
                  data-confirm={"Reject #{inst.domain} and its #{n} waiting requests?"}
                  class="inline-flex items-center gap-1 rounded-md border border-stone-300 px-2.5 py-1 text-xs font-medium text-red-800 transition hover:bg-red-50"
                >
                  <.icon name="hero-x-mark-mini" class="size-4" /> Reject
                </button>
              </div>
            </li>
          </ul>
        </section>

        <section
          id="requests-section"
          class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
        >
          <h2 class="mb-3 flex items-center gap-2 text-sm font-semibold text-stone-700">
            <.icon name="hero-queue-list" class="size-4" /> Recent requests
          </h2>
          <div class="relative overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="border-b border-stone-200 text-left text-[11px] uppercase tracking-wide text-stone-600">
                <tr>
                  <th class="py-1.5 font-medium">Link</th>
                  <th class="py-1.5 font-medium">Status</th>
                  <th class="py-1.5 font-medium">Note / email</th>
                  <th class="py-1.5 font-medium">Sent</th>
                  <th class="py-1.5"><span class="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody id="requests" phx-update="stream" class="divide-y divide-stone-100">
                <tr id="requests-empty" class="hidden only:table-row">
                  <td colspan="5" class="py-4 text-center text-xs text-stone-500">
                    No requests yet.
                  </td>
                </tr>
                <tr :for={{dom_id, r} <- @streams.requests} id={dom_id} class="align-top">
                  <td class="max-w-md py-1.5 pr-3">
                    <p class="truncate font-mono text-xs text-stone-900" title={r.url}>{r.url}</p>
                    <p class="text-[11px] text-stone-600">{r.institution.domain}</p>
                  </td>
                  <td class="py-1.5 pr-3">
                    <span class={["rounded px-1.5 py-0.5 text-[11px] font-medium", badge(r.status)]}>
                      {r.status}
                    </span>
                    <.link
                      :if={r.item_id}
                      navigate={~p"/items/#{r.item_id}"}
                      class="ml-1 text-xs text-amber-900 underline"
                    >
                      item
                    </.link>
                    <p :if={r.error} class="mt-0.5 max-w-xs text-[11px] text-rose-800">{r.error}</p>
                    <p
                      :if={r.status == "collection"}
                      id={"request-members-#{r.id}"}
                      class="mt-0.5 max-w-xs text-[11px] text-stone-700"
                    >
                      {r.label}: {member_summary(Map.get(@member_counts, r.id, %{}))}
                    </p>
                  </td>
                  <td class="max-w-xs py-1.5 pr-3 text-xs text-stone-700">
                    <p :if={r.note} class="line-clamp-3">{r.note}</p>
                    <p :if={r.email} class="text-stone-600">{r.email}</p>
                  </td>
                  <td class="py-1.5 pr-3 text-xs tabular-nums text-stone-600">
                    {Calendar.strftime(r.inserted_at, "%Y-%m-%d")}
                  </td>
                  <td class="py-1.5 text-right">
                    <button
                      :if={r.status == "pending"}
                      id={"reject-request-#{r.id}"}
                      phx-click="reject_request"
                      phx-value-id={r.id}
                      class="text-xs text-red-800 transition hover:underline"
                    >
                      reject
                    </button>
                    <button
                      :if={Map.get(@member_counts, r.id, %{})["failed"]}
                      id={"retry-members-#{r.id}"}
                      phx-click="retry_members"
                      phx-value-id={r.id}
                      class="text-xs text-stone-700 transition hover:underline"
                    >
                      retry failed items
                    </button>
                    <button
                      :if={r.status == "failed"}
                      id={"retry-request-#{r.id}"}
                      phx-click="retry_request"
                      phx-value-id={r.id}
                      class="text-xs text-stone-700 transition hover:underline"
                    >
                      retry
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section
          id="institutions-section"
          class="rounded-lg border border-stone-200 bg-white p-4 shadow-sm"
        >
          <h2 class="mb-1 flex items-center gap-2 text-sm font-semibold text-stone-700">
            <.icon name="hero-building-library" class="size-4" /> Institutions
          </h2>
          <p class="mb-3 max-w-2xl text-xs text-stone-600">
            The name is what the library and the contribute page show.
          </p>
          <ul id="institutions" phx-update="stream" class="divide-y divide-stone-100">
            <li
              :for={
                {dom_id, %{institution: inst, items: items, pending: pending}} <-
                  @streams.institutions
              }
              id={dom_id}
              class="flex flex-wrap items-center justify-between gap-3 py-2 text-sm"
            >
              <%= if @editing_id == inst.id do %>
                <.form
                  for={@rename_form}
                  id="rename-form"
                  phx-submit="rename"
                  class="flex flex-1 items-start gap-2"
                >
                  <div class="w-72">
                    <.input
                      field={@rename_form[:name]}
                      label={"Name for #{inst.domain}"}
                      maxlength="120"
                    />
                  </div>
                  <button
                    id="rename-save"
                    type="submit"
                    class="mt-7 rounded-md bg-stone-900 px-2.5 py-1 text-xs font-medium text-white"
                  >
                    Save
                  </button>
                  <button
                    id="rename-cancel"
                    type="button"
                    phx-click="cancel_edit"
                    class="mt-7 text-xs text-stone-600 underline"
                  >
                    Cancel
                  </button>
                </.form>
              <% else %>
                <div class="min-w-0">
                  <span class="font-medium text-stone-900">{inst.name}</span>
                  <span class="ml-1 text-xs text-stone-600">{inst.domain}</span>
                  <span class={["ml-2 rounded px-1.5 py-0.5 text-[11px]", badge(inst.status)]}>
                    {inst.status}
                  </span>
                </div>
                <div class="flex items-center gap-4 text-xs text-stone-600">
                  <span class="tabular-nums">{items} items · {pending} waiting</span>
                  <button
                    id={"edit-name-#{inst.id}"}
                    phx-click="edit_name"
                    phx-value-id={inst.id}
                    class="text-stone-800 underline"
                  >
                    rename
                  </button>
                </div>
              <% end %>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp badge("approved"), do: "bg-emerald-50 text-emerald-800"
  defp badge(s) when s in ["queued", "collection"], do: "bg-emerald-50 text-emerald-800"
  defp badge("pending"), do: "bg-amber-50 text-amber-900"
  defp badge("failed"), do: "bg-rose-50 text-rose-800"
  defp badge(_rejected), do: "bg-stone-100 text-stone-700"

  # "103 items: 90 queued, 10 pending, 3 failed"
  defp member_summary(counts) do
    total = counts |> Map.values() |> Enum.sum()
    by = counts |> Enum.sort() |> Enum.map_join(", ", fn {status, n} -> "#{n} #{status}" end)
    "#{total} items" <> if(by == "", do: "", else: ": " <> by)
  end
end
