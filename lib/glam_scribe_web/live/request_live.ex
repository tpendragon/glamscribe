defmodule GlamScribeWeb.RequestLive do
  @moduledoc """
  Anyone can ask us to queue an item from a library, archive or museum
  (`/request`), and follow what happened to the request
  (`/request/:public_id`). See `GlamScribe.ManifestRequests` for the checks
  (an `https` link on a public website, a per-address limit) and why
  nothing is fetched before an admin approves the institution.

  No sign-in: the status page's address is the requester's handle on it.
  Their email and note are never shown here.
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.ManifestRequests
  alias GlamScribeWeb.ClientIP

  @impl true
  def mount(_params, session, socket) do
    {:ok,
     socket
     # events only arrive over the websocket, where this is set
     |> assign(:client_ip, if(connected?(socket), do: ClientIP.from_socket(socket, session)))}
  end

  @impl true
  def handle_params(params, _uri, socket), do: {:noreply, apply_action(socket, params)}

  defp apply_action(%{assigns: %{live_action: :new}} = socket, _params) do
    socket
    |> assign(:page_title, "Request an item or collection")
    |> assign(:form, to_form(ManifestRequests.change(), as: :request))
  end

  defp apply_action(%{assigns: %{live_action: :show}} = socket, %{"public_id" => id}) do
    # an unknown id is a 404 (Ecto.NoResultsError)
    req = ManifestRequests.get_by_public_id!(id)
    members = if req.status == "collection", do: ManifestRequests.list_children(req), else: []

    socket
    |> assign(:page_title, "Your request")
    |> assign(:request, req)
    |> assign(:counts, Map.get(ManifestRequests.child_counts([req.id]), req.id, %{}))
    |> stream(:members, members, reset: true)
  end

  @impl true
  def handle_event("validate", %{"request" => params}, socket) do
    form = params |> ManifestRequests.change() |> Map.put(:action, :validate)
    {:noreply, assign(socket, :form, to_form(form, as: :request))}
  end

  def handle_event("submit", %{"request" => params}, socket) do
    case ManifestRequests.create(params, ip: socket.assigns.client_ip) do
      {:ok, req} ->
        {:noreply,
         socket
         |> put_flash(:info, "Thank you. We've received your request.")
         |> push_navigate(to: ~p"/request/#{req.public_id}")}

      {:error, {:rate_limited, secs}} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "You've sent a lot of requests recently. Please try again in about #{plural(div(secs + 59, 60), "minute")}."
         )}

      {:error, %Ecto.Changeset{} = cs} ->
        {:noreply, assign(socket, :form, to_form(cs, as: :request))}
    end
  end

  @impl true
  def render(%{live_action: :new} = assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto grid grid-cols-[minmax(0,1fr)] max-w-5xl gap-10 py-4 lg:grid-cols-[minmax(0,1.3fr)_minmax(0,1fr)]">
        <section aria-labelledby="request-heading">
          <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
            <span class="h-px w-6 bg-amber-700/60" /> Request
          </p>
          <h1 id="request-heading" class="font-text text-3xl tracking-tight text-stone-900">
            Request an item or collection
          </h1>
          <p class="mt-3 text-base leading-relaxed text-stone-700">
            Many libraries, archives and museums show old books and papers online as pictures. Send us the
            link to one of them and we'll add it to the queue, so volunteers can turn its pages
            into text that anyone can search and read.
          </p>

          <.form
            for={@form}
            id="request-form"
            phx-change="validate"
            phx-submit="submit"
            class="mt-6 space-y-4 rounded-xl border border-stone-200 bg-white p-5 shadow-sm"
          >
            <.input
              field={@form[:url]}
              type="url"
              label="Link to the item or collection"
              hint="Copy the address of the item's IIIF manifest from the institution's website, or of a IIIF collection to ask for all of its items. It must start with https://."
              placeholder="https://library.example.edu/iiif/item/manifest"
              autocomplete="off"
              required
              class={field_class()}
              error_class="border-rose-600 ring-2 ring-rose-600/20"
            />
            <.input
              field={@form[:note]}
              type="textarea"
              label="Anything we should know? (optional)"
              hint="For example, what the item is, or why it matters to you."
              rows="3"
              maxlength="1000"
              class={field_class()}
              error_class="border-rose-600 ring-2 ring-rose-600/20"
            />
            <.input
              field={@form[:email]}
              type="email"
              label="Your email (optional)"
              hint="Only used if we need to ask you about this request. It is never shown publicly."
              autocomplete="email"
              class={field_class()}
              error_class="border-rose-600 ring-2 ring-rose-600/20"
            />
            <button
              id="request-submit"
              type="submit"
              phx-disable-with="Sending…"
              class="inline-flex items-center gap-2 rounded-lg bg-stone-900 px-4 py-2 text-sm font-semibold text-white shadow-sm transition hover:-translate-y-px hover:bg-stone-700 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber-600"
            >
              <.icon name="hero-paper-airplane-mini" class="size-4" /> Send request
            </button>
          </.form>
        </section>

        <aside aria-labelledby="request-what-next" class="space-y-6 text-sm text-stone-700">
          <div>
            <h2 id="request-what-next" class="font-text text-xl text-stone-900">
              What happens next
            </h2>
            <ol class="mt-3 space-y-3">
              <li class="flex gap-3">
                <span class="grid size-6 shrink-0 place-items-center rounded-full bg-amber-100 text-xs font-semibold text-amber-900">
                  1
                </span>
                <span>
                  If we already work with that institution, the item joins the queue within a few
                  minutes.
                </span>
              </li>
              <li class="flex gap-3">
                <span class="grid size-6 shrink-0 place-items-center rounded-full bg-amber-100 text-xs font-semibold text-amber-900">
                  2
                </span>
                <span>
                  If it's an institution we haven't worked with yet, a person checks it first. We don't
                  visit the link until then.
                </span>
              </li>
              <li class="flex gap-3">
                <span class="grid size-6 shrink-0 place-items-center rounded-full bg-amber-100 text-xs font-semibold text-amber-900">
                  3
                </span>
                <span>
                  You get a page that shows how your request is doing. Keep its address to check
                  back later.
                </span>
              </li>
            </ol>
          </div>
          <details class="rounded-lg border border-stone-200 bg-white/70 px-4 py-3">
            <summary class="cursor-pointer font-medium text-stone-900">
              What is a IIIF manifest?
            </summary>
            <p class="mt-2 leading-relaxed">
              IIIF (say "triple-eye-eff") is a standard many libraries, archives and museums use
              to share images. A
              manifest is a small file that lists the pictures of an item's pages. Look for a IIIF
              logo or a "manifest" link near the item's viewer or download options.
            </p>
          </details>
        </aside>
      </div>
    </Layouts.app>
    """
  end

  def render(%{live_action: :show} = assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <section aria-labelledby="request-status-heading" class="mx-auto max-w-2xl py-4">
        <p class="mb-2 flex items-center gap-2 text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
          <span class="h-px w-6 bg-amber-700/60" /> Your request
        </p>
        <h1 id="request-status-heading" class="font-text text-3xl tracking-tight text-stone-900">
          {status_title(@request)}
        </h1>
        <div
          id="request-status"
          data-status={@request.status}
          class={[
            "mt-5 rounded-xl border p-5 text-base leading-relaxed",
            status_class(@request.status)
          ]}
        >
          <p>{status_text(@request)}</p>
          <p :if={@request.status == "failed" && @request.error} id="request-error" class="mt-2">
            {@request.error}
          </p>
          <p :if={@request.status == "collection"} id="request-collection-counts" class="mt-2">
            {collection_counts(@counts)}
          </p>
          <.link
            :if={match?(%GlamScribe.Library.Collection{}, @request.collection)}
            id="request-collection-link"
            navigate={~p"/?#{[collection: @request.collection.slug]}"}
            class="mt-3 inline-flex items-center gap-1 font-medium text-stone-900 underline underline-offset-4"
          >
            Browse “{@request.collection.title}” in the library
            <.icon name="hero-arrow-right-mini" class="size-4" />
          </.link>
          <.link
            :if={@request.item}
            id="request-item-link"
            navigate={~p"/items/#{@request.item_id}"}
            class="mt-3 inline-flex items-center gap-1 font-medium text-stone-900 underline underline-offset-4"
          >
            Open “{@request.item.label || "Untitled"}” in the library
            <.icon name="hero-arrow-right-mini" class="size-4" />
          </.link>
        </div>

        <dl class="mt-6 grid grid-cols-[minmax(0,1fr)] gap-3 text-sm sm:grid-cols-[9rem_minmax(0,1fr)]">
          <dt class="font-medium text-stone-600">Link</dt>
          <dd id="request-url" class="break-all text-stone-900">{@request.url}</dd>
          <dt class="font-medium text-stone-600">Institution</dt>
          <dd id="request-institution" class="text-stone-900">
            {@request.institution.name}
            <span class="text-stone-600">({@request.institution.domain})</span>
          </dd>
          <dt :if={@request.label} class="font-medium text-stone-600">Collection</dt>
          <dd :if={@request.label} id="request-label" class="text-stone-900">{@request.label}</dd>
          <dt :if={@request.parent} class="font-medium text-stone-600">Part of</dt>
          <dd :if={@request.parent} class="text-stone-900">
            <.link
              id="request-parent-link"
              navigate={~p"/request/#{@request.parent.public_id}"}
              class="underline underline-offset-4"
            >
              {@request.parent.label || @request.parent.url}
            </.link>
          </dd>
          <dt class="font-medium text-stone-600">Sent</dt>
          <dd class="text-stone-900">{Calendar.strftime(@request.inserted_at, "%-d %B %Y")}</dd>
        </dl>

        <section :if={@request.status == "collection"} aria-labelledby="members-heading" class="mt-8">
          <h2 id="members-heading" class="font-text text-xl text-stone-900">In this collection</h2>
          <ul
            id="request-members"
            phx-update="stream"
            class="mt-3 divide-y divide-stone-200 rounded-xl border border-stone-200 bg-white text-sm"
          >
            <li id="request-members-empty" class="hidden px-4 py-3 text-stone-600 only:block">
              Nothing in it could be requested.
            </li>
            <li
              :for={{dom_id, m} <- @streams.members}
              id={dom_id}
              class="flex items-center justify-between gap-3 px-4 py-2 transition hover:bg-stone-50"
            >
              <.link
                navigate={if m.item, do: ~p"/items/#{m.item_id}", else: ~p"/request/#{m.public_id}"}
                class="min-w-0 truncate text-stone-900 underline-offset-4 hover:underline"
                title={m.url}
              >
                {(m.item && m.item.label) || m.label || m.url}
              </.link>
              <span class={[
                "shrink-0 rounded-full border px-2 py-0.5 text-xs",
                status_class(m.status)
              ]}>
                {member_status(m.status)}
              </span>
            </li>
          </ul>
        </section>

        <p class="mt-8 flex flex-wrap gap-4 text-sm">
          <.link
            id="request-another"
            navigate={~p"/request"}
            class="font-medium text-amber-900 underline underline-offset-4"
          >
            Request another
          </.link>
          <.link navigate={~p"/"} class="font-medium text-amber-900 underline underline-offset-4">
            Go to the library
          </.link>
        </p>
      </section>
    </Layouts.app>
    """
  end

  defp field_class,
    do:
      "w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm text-stone-900 shadow-xs transition placeholder:text-stone-500 hover:border-stone-400 focus:border-amber-600 focus:outline-none focus:ring-4 focus:ring-amber-500/15"

  defp status_title(%{status: "queued"}), do: "Added to the queue"
  defp status_title(%{status: "collection"}), do: "Collection added"
  defp status_title(%{status: "rejected"}), do: "We can't add this one"
  defp status_title(%{status: "failed"}), do: "We couldn't read this link"
  defp status_title(%{institution: %{status: "approved"}}), do: "Adding it to the queue"
  defp status_title(_), do: "Waiting for a check"

  defp status_text(%{status: "queued"}),
    do: "The item is in the library. Volunteers will turn its pages into text as they go."

  defp status_text(%{status: "collection"}),
    do:
      "The link is a collection, so we asked for each of its items on its own. Each one joins the queue as we fetch it."

  defp status_text(%{status: "rejected"}),
    do: "We looked at this request and decided not to add it. Thank you for suggesting it."

  defp status_text(%{status: "failed"}),
    do:
      "We tried to read the link, but it didn't work. Check that it leads to a IIIF manifest and send it again."

  defp status_text(%{institution: %{status: "approved"} = inst}),
    do: "We already work with #{inst.name}. It should appear in the library in a few minutes."

  defp status_text(%{institution: inst}),
    do:
      "We haven't worked with #{inst.name} (#{inst.domain}) before, so a person will check it first. We won't visit the link until then."

  defp status_class(s) when s in ["queued", "collection"],
    do: "border-emerald-200 bg-emerald-50 text-emerald-950"

  defp status_class("rejected"), do: "border-stone-300 bg-stone-100 text-stone-900"
  defp status_class("failed"), do: "border-rose-200 bg-rose-50 text-rose-950"
  defp status_class(_), do: "border-amber-200 bg-amber-50 text-amber-950"

  defp member_status("queued"), do: "in the library"
  defp member_status("collection"), do: "a collection"
  defp member_status("failed"), do: "couldn't read"
  defp member_status("rejected"), do: "turned down"
  defp member_status(_pending), do: "waiting"

  # "4 items · 2 in the library · 1 waiting · 1 we couldn't read"
  defp collection_counts(counts) do
    total = counts |> Map.values() |> Enum.sum()
    queued = Map.get(counts, "queued", 0) + Map.get(counts, "collection", 0)

    [
      plural(total, "item"),
      "#{delimit(queued)} in the library",
      counts["pending"] && "#{delimit(counts["pending"])} waiting",
      counts["failed"] && "#{delimit(counts["failed"])} we couldn't read",
      counts["rejected"] && "#{delimit(counts["rejected"])} turned down"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" · ")
  end
end
