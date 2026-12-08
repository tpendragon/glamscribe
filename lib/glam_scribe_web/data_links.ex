defmodule GlamScribeWeb.DataLinks do
  @moduledoc """
  Absolute URLs of an item's public outputs (they go into IIIF documents and
  must resolve from anywhere), and the "Open in Clover" link.
  """
  use GlamScribeWeb, :verified_routes
  use Phoenix.Component

  import GlamScribeWeb.CoreComponents, only: [icon: 1]

  @clover "https://clover.iiif.library.northwestern.edu/"

  attr :item_id, :string, required: true
  attr :prefix, :string, default: "", doc: "prepended to each link's DOM id"
  attr :class, :string, default: nil

  @doc """
  An item's downloads, named by format, in the same order wherever an item's
  downloads appear (the item page, an institution's item list): Text (.txt),
  JSON Lines, ALTO XML, hOCR and the IIIF manifest.
  """
  def downloads(assigns) do
    assigns = assign(assigns, :manifest, manifest(assigns.item_id))

    ~H"""
    <a
      id={@prefix <> "download-text"}
      href={~p"/items/#{@item_id}/text.txt"}
      title="The text of every finished page, in reading order"
      class={@class}
    >
      Text (.txt)
    </a>
    <a
      id={@prefix <> "download-jsonl"}
      href={~p"/items/#{@item_id}/pages.jsonl"}
      title="One JSON object per page: text, blocks and how it was read (pages.jsonl)"
      class={@class}
    >
      JSON Lines
    </a>
    <a
      id={@prefix <> "download-alto"}
      href={~p"/items/#{@item_id}/alto.zip"}
      title="ALTO XML, one file per page (alto.zip)"
      class={@class}
    >
      ALTO XML
    </a>
    <a
      id={@prefix <> "download-hocr"}
      href={~p"/items/#{@item_id}/hocr.zip"}
      title="hOCR, one file per page (hocr.zip)"
      class={@class}
    >
      hOCR
    </a>
    <a
      id={@prefix <> "iiif-manifest"}
      href={@manifest}
      target="_blank"
      rel="noopener"
      title="IIIF manifest with the text as annotations"
      class={@class}
    >
      IIIF manifest
    </a>
    """
  end

  attr :item_id, :string, required: true

  @doc "The item page's downloads menu, the Clover link and the /data help link."
  def item_links(assigns) do
    assigns = assign(assigns, :manifest, manifest(assigns.item_id))

    ~H"""
    <details id="downloads-menu" class="group relative">
      <summary class="inline-flex cursor-pointer list-none items-center gap-1 rounded px-2 py-1 text-xs font-medium text-stone-600 ring-1 ring-stone-200 transition hover:bg-stone-50 [&::-webkit-details-marker]:hidden">
        <.icon name="hero-arrow-down-tray" class="size-3.5" /> Download
        <.icon
          name="hero-chevron-down-mini"
          class="size-3.5 transition-transform group-open:rotate-180"
        />
      </summary>
      <div class="absolute right-0 z-20 mt-1 flex w-44 flex-col rounded-md bg-white py-1 shadow-lg ring-1 ring-stone-200">
        <.downloads
          item_id={@item_id}
          class="px-3 py-1.5 text-xs text-stone-700 transition hover:bg-amber-50 hover:text-stone-900"
        />
      </div>
    </details>
    <a
      id="open-in-clover"
      href={clover_url(@manifest)}
      target="_blank"
      rel="noopener"
      title="Open in the Clover IIIF viewer"
      class="inline-flex items-center gap-1 rounded px-2 py-1 text-xs font-medium text-stone-600 ring-1 ring-stone-200 transition hover:bg-stone-50"
    >
      Clover <.icon name="hero-arrow-top-right-on-square-mini" class="size-3" />
    </a>
    <.link
      id="data-docs-link"
      navigate={~p"/data"}
      title="Formats and downloads"
      aria-label="About the formats and downloads"
      class="text-stone-400 transition hover:text-stone-700"
    >
      <.icon name="hero-question-mark-circle" class="size-4" />
    </.link>
    """
  end

  def iiif_base(item_id), do: url(~p"/iiif/items/#{item_id}")
  def manifest(item_id), do: url(~p"/iiif/items/#{item_id}/manifest.json")
  def annotations(item_id), do: url(~p"/items/#{item_id}/annotations.json")
  def transcription(item_id), do: url(~p"/iiif/items/#{item_id}/transcription.json")

  @doc "The `urls` map `GlamScribe.IIIF.Fork.build/5` takes."
  def fork_urls(item_id) do
    %{
      manifest: manifest(item_id),
      base: iiif_base(item_id),
      homepage: url(~p"/items/#{item_id}"),
      jsonl: url(~p"/items/#{item_id}/pages.jsonl"),
      text: url(~p"/items/#{item_id}/text.txt"),
      schema: GlamScribeWeb.Endpoint.url() <> "/schema/glam_scribe.page.v2.json",
      search: search(item_id)
    }
  end

  @doc "The item's IIIF Content Search services, versions 1 and 2."
  def search(item_id),
    do: %{
      v1: url(~p"/iiif/items/#{item_id}/search/1"),
      v2: url(~p"/iiif/items/#{item_id}/search/2")
    }

  @doc "Content Search over a source manifest's own canvases, versions 1 and 2."
  def source_search(manifest_url),
    do: %{
      v1: url(~p"/iiif/search/1/#{manifest_url}"),
      v2: url(~p"/iiif/search/2/#{manifest_url}")
    }

  @doc """
  Clover's viewer (its homepage; the old samvera-labs.github.io demo page
  now points there) opened on a manifest through the IIIF Content State API:
  `?iiif-content=` carries the content state `{"id": manifest, "type":
  "Manifest"}`, URI-component-encoded then base64url-encoded without
  padding, as the Content State spec and Clover's docs describe.

      iex> GlamScribeWeb.DataLinks.clover_url("https://x.org/m.json")
      "https://clover.iiif.library.northwestern.edu/?iiif-content=" <>
        GlamScribeWeb.DataLinks.content_state("https://x.org/m.json")
  """
  def clover_url(manifest_url), do: @clover <> "?iiif-content=" <> content_state(manifest_url)

  @doc "A base64url-encoded IIIF Content State naming a manifest."
  def content_state(manifest_url) do
    %{"id" => manifest_url, "type" => "Manifest"}
    |> Jason.encode!()
    |> URI.encode(&URI.char_unreserved?/1)
    |> Base.url_encode64(padding: false)
  end
end
