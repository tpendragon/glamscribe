defmodule GlamScribeWeb.DataHTML do
  @moduledoc "Templates for `GlamScribeWeb.DataController`."
  use GlamScribeWeb, :html

  embed_templates "data_html/*"

  @record_fields [
    {"schema", "string", "Always \"glam_scribe.page/2\"."},
    {"record_id", "string", "\"<item_id>/<canvas_index>\", stable for a page."},
    {"item_id", "string",
     "GlamScribe item id, stable and derived from the source manifest's address (the UUID in it, if it has one; otherwise a hash of the address)."},
    {"item_label", "string | null", "The item's title."},
    {"manifest_url", "string",
     "GlamScribe's IIIF manifest for the item, with the OCR as annotations."},
    {"canvas_id", "string", "The page's canvas in GlamScribe's manifest."},
    {"canvas_index", "integer", "0-based position of the page in the item."},
    {"canvas_label", "string | null", "Canvas label, e.g. a folio or page number."},
    {"image_service", "string | null", "IIIF Image API base URL of the page image."},
    {"width, height", "integer | null", "Full-resolution image size in pixels."},
    {"text", "string",
     "Reading text: region texts in reading order, separated by blank lines, page numbers removed."},
    {"text_sha256", "string", "Lowercase hex SHA-256 of text (UTF-8)."},
    {"languages", "string[]", "BCP 47 tags from the catalog language (empty when unknown)."},
    {"language_name", "string | null", "The catalog language as written."},
    {"scripts", "string[]", "ISO 15924 script codes, e.g. Latn, Grek, Hebr."},
    {"regions", "object[]", "Layout regions in reading order (below)."},
    {"provenance", "object", "What produced the result (below)."},
    {"created_at, updated_at", "string",
     "ISO 8601 UTC timestamps (page added; result last changed)."}
  ]

  @region_fields [
    {"id", "string", "\"r<order>\", unique within the record."},
    {"bbox", "[x, y, w, h]", "Integers, full-resolution pixels, origin top-left."},
    {"label", "string | null",
     "Layout class: text, title, header, footer, page_number, table, figure, caption, page, …"},
    {"order", "integer", "0-based reading order."},
    {"text", "string | null",
     "Region text; null for figures, or when the page was read whole (then see text)."},
    {"confidence", "number | null",
     "exp(mean token log-probability) of the kept reading, 0–1, when the model reports it."},
    {"layout_score", "number | null", "The layout detector's score."},
    {"model", "string | null", "The model that read the region."},
    {"source", "\"layout\" | \"model\"",
     "The layout model's box (run on every page; a page read whole keeps these unused), or the reading model's own (Chandra reports one per block). Annotations use the model's boxes when a page has them."}
  ]

  @provenance_fields [
    {"pipeline", "string | null", "\"volunteer:<pipeline>\" when read by a volunteer."},
    {"worker_type", "string | null",
     "browser (the volunteer page), cli (a command-line volunteer), coordinator (the server), or null."},
    {"models", "string[]", "Recognition models used."},
    {"layout_model", "string | null", "Layout detector."},
    {"runtime, client", "string | null",
     "Browser runtime, or the command-line volunteer's version."},
    {"route", "object | null",
     "The page router's decision: pipeline, reason, scripts, language, rotate, layout, table_kind, material, has_text."},
    {"contributions", "integer | null", "Agreeing volunteer readings behind the result."},
    {"elapsed_ms", "integer | null", "Time spent reading the page."}
  ]

  def record_fields, do: @record_fields
  def region_fields, do: @region_fields
  def provenance_fields, do: @provenance_fields

  attr :id, :string, required: true
  attr :rows, :list, required: true

  def field_table(assigns) do
    ~H"""
    <div class="relative overflow-x-auto rounded-lg ring-1 ring-stone-200">
      <table id={@id} class="w-full text-left text-sm">
        <thead class="bg-stone-50 text-xs uppercase tracking-wide text-stone-500">
          <tr>
            <th class="px-3 py-2 font-medium">Key</th>
            <th class="px-3 py-2 font-medium">Type</th>
            <th class="px-3 py-2 font-medium">Meaning</th>
          </tr>
        </thead>
        <tbody class="divide-y divide-stone-100">
          <tr :for={{key, type, meaning} <- @rows} class="transition-colors hover:bg-amber-50/40">
            <td class="whitespace-nowrap px-3 py-2 font-mono text-xs text-stone-900">{key}</td>
            <td class="whitespace-nowrap px-3 py-2 font-mono text-xs text-stone-500">{type}</td>
            <td class="px-3 py-2 text-stone-700">{meaning}</td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end
end
