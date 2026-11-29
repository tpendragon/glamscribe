defmodule OcrRunnerWeb.ItemLive do
  use OcrRunnerWeb, :live_view

  alias OcrRunner.{Library, Models}
  alias OcrRunnerWeb.{PipelineVisibility, UserAuth}

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    item = Library.get_item_summary!(id)
    if connected?(socket), do: Library.subscribe(id)

    summaries = Library.list_page_summaries(id)

    {:ok,
     socket
     |> assign(:item, item)
     |> assign(:page_title, item.label || item.id)
     |> assign(:page_count, length(summaries))
     |> assign(:ids_by_index, Map.new(summaries, &{&1.canvas_index, &1.id}))
     |> assign(:status_by_id, Map.new(summaries, &{&1.id, &1.status}))
     |> assign(:index, nil)
     |> assign(:current, nil)
     |> assign(:mode, :regions)
     |> assign(:full_text, nil)
     |> assign(:pipeline_options, Models.pipelines() |> Map.keys() |> Enum.sort())
     |> assign(:reprocess_form, to_form(%{"pipeline" => item.pipeline}, as: :reprocess))
     |> stream_configure(:pages, dom_id: &"thumb-#{&1.id}")
     |> stream(:pages, summaries)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    n = parse_int(params["page"], 1)
    index = n |> Kernel.-(1) |> max(0) |> min(max(socket.assigns.page_count - 1, 0))
    old = socket.assigns.index

    socket =
      socket
      |> assign(:index, index)
      |> assign(:current, load_page(socket.assigns.item.id, index, socket.assigns.page_count))

    # re-render the old and new thumbnails so the "current" ring moves
    socket =
      if old != nil and old != index do
        [old, index]
        |> Enum.map(&Map.get(socket.assigns.ids_by_index, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.reduce(socket, fn id, s ->
          stream_insert(s, :pages, Library.get_page_summary!(id))
        end)
      else
        socket
      end

    {:noreply, socket}
  end

  defp load_page(_item_id, _index, 0), do: nil
  defp load_page(item_id, index, _), do: Library.get_page!(item_id, index)

  defp parse_int(nil, d), do: d

  defp parse_int(s, d) do
    case Integer.parse(s) do
      {i, _} -> i
      :error -> d
    end
  end

  @impl true
  def handle_event("nav", %{"dir" => dir}, socket) do
    target = socket.assigns.index + dir

    if target >= 0 and target < socket.assigns.page_count do
      {:noreply, push_patch(socket, to: page_path(socket.assigns.item, target))}
    else
      {:noreply, socket}
    end
  end

  # Full-text scroll-spy: the reader scrolled another page's text into view.
  # Replace the URL (no history entry); the client won't re-scroll.
  def handle_event("spy_page", %{"index" => index}, socket) when is_integer(index) do
    if index != socket.assigns.index and index >= 0 and index < socket.assigns.page_count do
      {:noreply, push_patch(socket, to: page_path(socket.assigns.item, index), replace: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_mode", _, socket) do
    case socket.assigns.mode do
      :regions ->
        {:noreply,
         socket
         |> assign(:mode, :full)
         |> assign(:full_text, Library.reading_pages(socket.assigns.item.id))}

      :full ->
        {:noreply, socket |> assign(:mode, :regions) |> assign(:full_text, nil)}
    end
  end

  # admins only (the form is hidden from everyone else)
  def handle_event("reprocess", %{"reprocess" => %{"pipeline" => pipeline}}, socket) do
    cond do
      not UserAuth.admin?(socket) ->
        UserAuth.refuse(socket)

      Map.has_key?(Models.pipelines(), pipeline) ->
        Library.reprocess_item(socket.assigns.item.id, pipeline)

        {:noreply,
         socket
         |> put_flash(:info, requeued_message(socket.assigns.page_count, pipeline))
         |> assign(:item, Library.get_item_summary!(socket.assigns.item.id))}

      true ->
        {:noreply, put_flash(socket, :error, "Unknown pipeline #{pipeline}")}
    end
  end

  @impl true
  def handle_info({:page_updated, _item_id, page_id}, socket) do
    summary = Library.get_page_summary!(page_id)
    current = socket.assigns.current

    socket =
      socket
      |> stream_insert(:pages, summary)
      |> update(:status_by_id, &Map.put(&1, page_id, summary.status))

    socket =
      if current && current.id == page_id,
        do: assign(socket, :current, Library.get_page_by_id!(page_id)),
        else: socket

    socket =
      if socket.assigns.mode == :full,
        do: assign(socket, :full_text, Library.reading_pages(socket.assigns.item.id)),
        else: socket

    {:noreply, socket}
  end

  def handle_info({:item_updated, id}, socket) do
    {:noreply, assign(socket, :item, Library.get_item_summary!(id))}
  end

  defp page_path(item, index), do: ~p"/items/#{item.id}?page=#{index + 1}"

  defp done_count(status_by_id), do: Enum.count(status_by_id, fn {_, s} -> s == "done" end)

  defp rtl?(item), do: item.viewing_direction in ["right-to-left", "rightToLeft"]

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:library} full_bleed>
      <:crumbs>
        <span class="truncate font-medium text-stone-800" dir="auto">{@item.label || @item.id}</span>
      </:crumbs>
      <div
        id="item-viewer"
        phx-hook=".ItemViewer"
        data-rtl={to_string(rtl?(@item))}
        class="grid h-[calc(100vh-2.75rem)] grid-cols-[7.5rem_minmax(0,1fr)_minmax(22rem,30rem)]"
      >
        <%!-- thumbnails --%>
        <aside class="overflow-y-auto border-r border-stone-200 bg-stone-100/70 p-2">
          <div id="thumbs" phx-update="stream" class="flex flex-col gap-2">
            <.link
              :for={{dom_id, p} <- @streams.pages}
              id={dom_id}
              patch={page_path(@item, p.canvas_index)}
              data-current={p.canvas_index == @index && "true"}
              class={[
                "group relative block rounded p-1 transition",
                if(p.canvas_index == @index,
                  do: "bg-white shadow ring-2 ring-amber-500",
                  else: "hover:bg-white/70"
                )
              ]}
            >
              <img
                src={"#{p.image_service}/full/!150,150/0/default.jpg"}
                loading="lazy"
                alt={p.label}
                class="mx-auto block max-h-36 w-auto bg-stone-200"
              />
              <div class="mt-0.5 flex items-center justify-between gap-1 text-[10px] text-stone-500">
                <span class="truncate">{p.canvas_index + 1} · {p.label}</span>
                <span
                  class={["size-1.5 shrink-0 rounded-full", thumb_dot(p.status)]}
                  title={p.status}
                />
              </div>
            </.link>
          </div>
        </aside>

        <%!-- page image --%>
        <section class="flex min-w-0 flex-col overflow-hidden bg-stone-200/60">
          <div class="flex items-center gap-3 border-b border-stone-200 bg-white px-3 py-1.5 text-sm">
            <.link
              :if={@index && @index > 0}
              patch={page_path(@item, @index - 1)}
              id="prev-page"
              class="rounded p-1 text-stone-500 hover:bg-stone-100 hover:text-stone-900"
              title="Previous page (←)"
            >
              <.icon name="hero-chevron-left" class="size-4" />
            </.link>
            <span class="tabular-nums text-stone-600">
              Page <strong class="text-stone-900">{(@index || 0) + 1}</strong> / {@page_count}
            </span>
            <.link
              :if={@index && @index < @page_count - 1}
              patch={page_path(@item, @index + 1)}
              id="next-page"
              class="rounded p-1 text-stone-500 hover:bg-stone-100 hover:text-stone-900"
              title="Next page (→)"
            >
              <.icon name="hero-chevron-right" class="size-4" />
            </.link>
            <span :if={@current} class="text-stone-400">{@current.label}</span>
            <span :if={@current} class="ml-auto flex items-center gap-2">
              <.status_pill status={@current.status} />
              <.chip :if={@current.pipeline} id="page-pipeline">
                {PipelineVisibility.label(@current.pipeline, @current_scope)}
              </.chip>
              <.chip
                :if={is_map(@current.route) and @current.route["pipeline"]}
                id="page-route"
                title={route_title(@current.route["pipeline"], @current_scope)}
                class="!font-sans"
              >
                {OcrRunner.PageRouter.describe_reason(@current.route["reason"])}
              </.chip>
              <.chip
                :if={is_map(@current.route) and @current.route["table_kind"] in ["table", "toc"]}
                id="page-table-kind"
                class="!font-sans"
              >
                {if @current.route["table_kind"] == "toc", do: "table of contents", else: "table"}
              </.chip>
              <.chip :if={@current.stats["elapsed_ms"]}>{secs(@current.stats["elapsed_ms"])}</.chip>
              <.chip :if={(@current.stats["flagged"] || 0) > 0} class="!bg-red-50 !text-red-700">
                {@current.stats["flagged"]} flagged
              </.chip>
            </span>
          </div>
          <div class="flex-1 overflow-auto p-4">
            <%= if @current do %>
              <div
                class="mx-auto"
                style={"max-width: calc((100vh - 7rem) * #{(@current.width || 1) / max(@current.height || 1, 1)})"}
              >
                <.page_image
                  id="page-image"
                  image_service={@current.image_service}
                  width={@current.width}
                  height={@current.height}
                  regions={in_reading_order(@current.regions || [])}
                  alt={@current.label}
                />
              </div>
            <% else %>
              <div class="py-20 text-center text-stone-400">This item has no pages.</div>
            <% end %>
          </div>
        </section>

        <%!-- text panel --%>
        <aside class="flex min-w-0 flex-col overflow-hidden border-l border-stone-200 bg-white">
          <div class="space-y-2 border-b border-stone-200 px-3 py-2">
            <div class="flex items-center gap-2">
              <.status_pill status={@item.status} />
              <.progress done={done_count(@status_by_id)} total={@page_count} />
              <div class="ml-auto flex items-center gap-1">
                <button
                  id="toggle-full-text"
                  phx-click="toggle_mode"
                  class={[
                    "inline-flex items-center gap-1 rounded px-2 py-1 text-xs font-medium transition",
                    if(@mode == :full,
                      do: "bg-stone-900 text-white",
                      else: "text-stone-600 ring-1 ring-stone-200 hover:bg-stone-50"
                    )
                  ]}
                >
                  <.icon name="hero-document-text" class="size-3.5" /> Full text
                </button>
                <a
                  id="download-text"
                  href={~p"/items/#{@item.id}/text.txt"}
                  class="inline-flex items-center gap-1 rounded px-2 py-1 text-xs font-medium text-stone-600 ring-1 ring-stone-200 transition hover:bg-stone-50"
                >
                  <.icon name="hero-arrow-down-tray" class="size-3.5" /> .txt
                </a>
                <OcrRunnerWeb.DataLinks.item_links item_id={@item.id} />
              </div>
            </div>
            <.form
              :if={admin?(@current_scope)}
              for={@reprocess_form}
              id="reprocess-form"
              phx-submit="reprocess"
              class="flex items-center gap-2"
            >
              <span class="text-xs text-stone-500">Reprocess with</span>
              <select
                name={@reprocess_form[:pipeline].name}
                id="reprocess-pipeline"
                class="rounded border border-stone-300 bg-white px-1.5 py-0.5 font-mono text-xs focus:outline-none focus:ring-2 focus:ring-stone-200"
              >
                {Phoenix.HTML.Form.options_for_select(
                  @pipeline_options,
                  @reprocess_form[:pipeline].value
                )}
              </select>
              <button
                type="submit"
                data-confirm={"Re-run OCR on all #{@page_count} pages?"}
                class="inline-flex items-center gap-1 rounded bg-stone-100 px-2 py-0.5 text-xs font-medium text-stone-700 ring-1 ring-stone-200 transition hover:bg-amber-100 hover:ring-amber-300"
              >
                <.icon name="hero-arrow-path" class="size-3.5" /> Run
              </button>
              <a
                href={@item.manifest_url}
                target="_blank"
                rel="noopener"
                class="ml-auto text-xs text-stone-400 hover:text-stone-700"
                title="IIIF manifest"
              >
                manifest <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
              </a>
            </.form>
            <div :if={!admin?(@current_scope)} class="flex items-center">
              <a
                href={@item.manifest_url}
                target="_blank"
                rel="noopener"
                class="ml-auto text-xs text-stone-400 hover:text-stone-700"
                title="IIIF manifest"
              >
                manifest <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
              </a>
            </div>
          </div>

          <div id="text-panel" class="flex-1 overflow-y-auto">
            <%= cond do %>
              <% @mode == :full -> %>
                <div id="full-text" data-current={@index} class="flex flex-col pb-[60vh]">
                  <section
                    :for={p <- @full_text}
                    id={"ft-page-#{p.index}"}
                    data-page={p.index}
                    class={[
                      "border-l-2 px-4 py-3",
                      if(p.index == @index,
                        do: "border-stone-800 bg-white",
                        else: "border-transparent"
                      )
                    ]}
                  >
                    <.link
                      patch={page_path(@item, p.index)}
                      class="mb-1 block text-[11px] font-medium uppercase tracking-wide text-stone-400 hover:text-stone-700"
                    >
                      {p.label || "page #{p.index + 1}"}
                      <span :if={p.status != "done"} class="normal-case">· {p.status}</span>
                    </.link>
                    <pre
                      phx-no-format
                      dir="auto"
                      class="ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800"
                    >{p.text}</pre>
                  </section>
                </div>
              <% @current == nil -> %>
                <div></div>
              <% @current.status == "error" -> %>
                <div class="m-3 rounded border border-red-200 bg-red-50 p-3 font-mono text-xs text-red-800">
                  {@current.error}
                </div>
              <% (@current.regions || []) == [] and @current.text in [nil, ""] -> %>
                <div class="flex flex-col items-center gap-2 py-16 text-sm text-stone-400">
                  <.icon
                    name={
                      if(@current.status in ~w(queued processing),
                        do: "hero-arrow-path",
                        else: "hero-document"
                      )
                    }
                    class={["size-6", @current.status in ~w(queued processing) && "animate-spin"]}
                  /> No text yet ({@current.status})
                </div>
              <% (@current.regions || []) == [] -> %>
                <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format>{@current.text}</div>
              <% whole_page_reading?(@current) -> %>
                <%!-- a whole-page model read the page; its regions are layout only --%>
                <div id="whole-page-text">
                  <div class="flex items-center gap-1.5 border-b border-stone-100 px-3 py-2 text-xs text-stone-500">
                    <.icon name="hero-document-text" class="size-4" /> Read as a whole page by
                    <.chip>{PipelineVisibility.label(page_model(@current), @current_scope)}</.chip>
                    <span class="text-stone-400">· boxes show layout only</span>
                  </div>
                  <div dir="auto" class="ocr-text whitespace-pre-wrap p-4 text-[15px]" phx-no-format>{@current.text}</div>
                </div>
              <% true -> %>
                <ol id="region-blocks" class="divide-y divide-stone-100">
                  <li
                    :for={{r, i} <- Enum.with_index(in_reading_order(@current.regions))}
                    id={"block-#{i}"}
                    data-region={i}
                    class="region-block cursor-default px-3 py-2"
                  >
                    <div class="mb-1 flex flex-wrap items-center gap-1.5">
                      <span
                        class="grid h-4 min-w-5 place-items-center rounded-sm px-1 font-mono text-[10px] font-semibold text-white"
                        style={"background-color: #{label_color(r["label"])}"}
                      >
                        {i + 1}
                      </span>
                      <.label_chip label={r["label"] || "?"} />
                      <.chip :if={r["model"]} title={attempts_title(r)}>
                        {r["model"]}<span :if={r["tier"]} class="ml-1 text-stone-400">t{r["tier"]}</span>
                      </.chip>
                      <span
                        :for={f <- flags(r)}
                        class="rounded bg-red-50 px-1.5 py-0.5 font-mono text-[10px] font-medium text-red-700 ring-1 ring-red-200"
                      >
                        {f}
                      </span>
                    </div>
                    <%= if r["text"] in [nil, ""] do %>
                      <div class="text-xs italic text-stone-400">no text ({r["label"]})</div>
                    <% else %>
                      <div
                        dir="auto"
                        class={[
                          "ocr-text whitespace-pre-wrap break-words text-[15px] text-stone-800",
                          label_group(r["label"]) == :title && "font-semibold",
                          label_group(r["label"]) == :furniture && "text-sm text-stone-500"
                        ]}
                        phx-no-format
                      >{r["text"]}</div>
                    <% end %>
                  </li>
                </ol>
            <% end %>
          </div>
        </aside>
      </div>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".ItemViewer">
        export default {
          mounted() {
            this.onKey = (e) => {
              const t = e.target
              if (t && (t.isContentEditable || ["INPUT", "SELECT", "TEXTAREA"].includes(t.tagName))) return
              if (e.metaKey || e.ctrlKey || e.altKey) return
              const rtl = this.el.dataset.rtl === "true"
              let dir = 0
              if (e.key === "ArrowRight") dir = rtl ? -1 : 1
              if (e.key === "ArrowLeft") dir = rtl ? 1 : -1
              if (dir !== 0) { e.preventDefault(); this.pushEvent("nav", {dir}) }
            }
            window.addEventListener("keydown", this.onKey)

            this.hot = null
            this.setHot = (idx) => {
              if (this.hot === idx) return
              this.el.querySelectorAll(".is-hot").forEach(n => n.classList.remove("is-hot"))
              this.hot = idx
              if (idx == null) return
              this.el.querySelectorAll(`.region-box[data-region="${idx}"], .region-block[data-region="${idx}"]`)
                .forEach(n => n.classList.add("is-hot"))
            }
            this.el.addEventListener("mouseover", (e) => {
              const r = e.target.closest("[data-region]")
              this.setHot(r ? r.dataset.region : null)
            })
            this.el.addEventListener("mouseleave", () => this.setHot(null))
            this.el.addEventListener("click", (e) => {
              const g = e.target.closest("svg [data-region]")
              if (!g) return
              const block = this.el.querySelector(`.region-block[data-region="${g.dataset.region}"]`)
              if (block) block.scrollIntoView({block: "center", behavior: "smooth"})
            })
            this.scrollThumb()
            this.syncFullText()
          },
          updated() { this.hot = null; this.scrollThumb(); this.syncFullText() },
          // Full-text mode: keep the text pane and the page image in sync.
          syncFullText() {
            const ft = this.el.querySelector("#full-text")
            if (!ft) { if (this.spy) { this.spy.disconnect(); this.spy = null; this.ftEl = null }; return }
            const panel = this.el.querySelector("#text-panel")
            const cur = ft.dataset.current
            // page changed by nav/thumbnail/arrow keys (not by our own scrolling): jump to it
            if (cur !== this.lastSpied && cur !== this.lastShown) {
              const sec = ft.querySelector(`#ft-page-${cur}`)
              if (sec) { this.programmatic = true; sec.scrollIntoView({block: "start"}); setTimeout(() => this.programmatic = false, 150) }
            }
            this.lastShown = cur
            if (this.ftEl === ft) return
            if (this.spy) this.spy.disconnect()
            this.ftEl = ft
            // the section crossing the top third of the panel is the "current" page
            this.spy = new IntersectionObserver((entries) => {
              if (this.programmatic) return
              const vis = entries.filter(e => e.isIntersecting)
              if (!vis.length) return
              const top = vis.sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top)[0]
              const idx = top.target.dataset.page
              if (idx !== this.lastShown) { this.lastSpied = idx; this.lastShown = idx; this.pushEvent("spy_page", {index: parseInt(idx, 10)}) }
            }, {root: panel, rootMargin: "0px 0px -66% 0px", threshold: 0})
            ft.querySelectorAll("section[data-page]").forEach(s => this.spy.observe(s))
          },
          scrollThumb() {
            const cur = this.el.querySelector('#thumbs [data-current="true"]')
            if (cur) cur.scrollIntoView({block: "nearest"})
          },
          destroyed() { window.removeEventListener("keydown", this.onKey); if (this.spy) this.spy.disconnect() }
        }
      </script>
    </Layouts.app>
    """
  end

  defp admin?(scope), do: OcrRunner.Accounts.Scope.admin?(scope)

  defp route_title(pipeline, scope) do
    if PipelineVisibility.public?(pipeline) or admin?(scope),
      do: "Routed to #{OcrRunner.PipelineInfo.tooltip(pipeline)}",
      else: "Routed to #{PipelineVisibility.neutral()}"
  end

  defp thumb_dot("done"), do: "bg-emerald-500"
  defp thumb_dot("processing"), do: "bg-sky-500 animate-pulse"
  defp thumb_dot("queued"), do: "bg-amber-400"
  defp thumb_dot("error"), do: "bg-red-500"
  defp thumb_dot(_), do: "bg-stone-300"

  # Text read from the whole page while the regions (layout boxes) carry
  # none of their own: show the page text rather than a list of empty boxes.
  defp whole_page_reading?(page) do
    page.text not in [nil, ""] and
      Enum.all?(page.regions || [], &(&1["text"] in [nil, ""]))
  end

  defp page_model(page) do
    Enum.find_value(page.regions || [], page.pipeline, fn r ->
      r["label"] == "page" && r["model"]
    end)
  end

  defp attempts_title(r) do
    r
    |> Map.get("attempts", [])
    |> List.wrap()
    |> Enum.map(fn a ->
      flags = a |> Map.get("flags", []) |> List.wrap() |> Enum.join(",")

      "t#{a["tier"]} #{a["model"]}: #{if a["ok"], do: "ok", else: "rejected"} #{a["ms"]}ms #{a["tokens"]}tok #{flags}"
    end)
    |> Enum.join("\n")
  end

  defp requeued_message(n, pipeline) do
    if Library.process_with() == :volunteers,
      do: "Offered #{n} pages to volunteers again (#{pipeline})",
      else: "Re-queued #{n} pages with #{pipeline}"
  end
end
