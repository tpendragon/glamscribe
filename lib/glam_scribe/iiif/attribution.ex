defmodule GlamScribe.IIIF.Attribution do
  @moduledoc """
  Who to credit and where to send readers for an item, from its source
  manifest: the holding library's own page for it (`homepage`) and the
  archive that holds it (`holding`), stored on the item
  (`GlamScribe.Library.Item`) and kept in step whenever its manifest is
  stored (`GlamScribe.IIIF.ManifestStore.put/2`).

  Manifests say these in different places (as of December 2026):

    * the item's page: IIIF 3's `homepage` (Columbia, Dartmouth, Duke,
      Northwestern, Texas A&M, Yale); IIIF 2's `related` (Brown) or a
      `rendering` in HTML (Figgy's ark); or a link in a metadata entry,
      "Source" (CONTENTdm), "Available Online" (Stanford, Penn),
      "Permalink", or failing those the catalog record (Harvard's
      "HOLLIS+").
    * the archive: a metadata entry, "Contributing Institution" (CONTENTdm),
      "Repository" (CONTENTdm's HBCU libraries, Yale, Dartmouth, Harvard),
      "Rendered Holding Location" (Figgy), "Physical Location" (Penn),
      "Location" (Columbia); else IIIF 3's `provider` (Duke, Northwestern).
  """

  import Ecto.Query

  alias GlamScribe.IIIF.{ItemManifest, ManifestStore}
  alias GlamScribe.Library.Item
  alias GlamScribe.Repo

  # metadata entries that link to the item's own page, best first
  @page_labels ["source", "available online", "permalink", "permanent url", "permanent link"]
  # ... and, failing those, to its catalog record
  @catalog_labels ["hollis+", "hollis", "catalog record", "additional information", "identifier"]
  @holding_labels [
    "contributing institution",
    "repository",
    "holding location",
    "rendered holding location",
    "physical location",
    "location",
    "institution"
  ]

  @doc """
  `%{homepage: url | nil, holding: name | nil}` for a source manifest's JSON.

      iex> GlamScribe.IIIF.Attribution.of(%{
      ...>   "metadata" => [
      ...>     %{"label" => "Repository", "value" => "Tuskegee University Archives"},
      ...>     %{"label" => "Source", "value" => ~s(<span>From: <a href="https://hbcudigitallibrary.auctr.edu/digital/collection/tuld/id/0">A</a></span>)}
      ...>   ]
      ...> })
      %{homepage: "https://hbcudigitallibrary.auctr.edu/digital/collection/tuld/id/0", holding: "Tuskegee University Archives"}
      iex> GlamScribe.IIIF.Attribution.of(%{"homepage" => [%{"id" => "https://collections.library.yale.edu/catalog/1", "format" => "text/html"}],
      ...>   "provider" => [%{"label" => %{"en" => ["Yale Library"]}}]})
      %{homepage: "https://collections.library.yale.edu/catalog/1", holding: "Yale Library"}
      iex> GlamScribe.IIIF.Attribution.of(%{"label" => "nothing to go on"})
      %{homepage: nil, holding: nil}
  """
  def of(json) when is_map(json) do
    %{homepage: homepage(json), holding: holding(json)}
  end

  def of(_), do: %{homepage: nil, holding: nil}

  defp homepage(json) do
    first_url(json["homepage"]) || first_url(json["related"]) || html_rendering(json) ||
      metadata_url(json, @page_labels) || metadata_url(json, @catalog_labels)
  end

  # IIIF links: a URL, `{"id"|"@id"}`, or a list of them; an HTML page first
  defp first_url(nil), do: nil
  defp first_url(links) when is_binary(links), do: web_url(links)

  defp first_url(links) do
    links = List.wrap(links) |> Enum.filter(&is_map/1)
    html = Enum.filter(links, &(&1["format"] == "text/html"))
    Enum.find_value(html ++ links, &web_url(&1["id"] || &1["@id"]))
  end

  defp html_rendering(json) do
    json["rendering"]
    |> List.wrap()
    |> Enum.find_value(fn
      %{"format" => "text/html"} = r -> web_url(r["id"] || r["@id"])
      _ -> nil
    end)
  end

  # the first link in the first entry (by `labels`' order) that has one
  defp metadata_url(json, labels) do
    entries = metadata(json)

    Enum.find_value(labels, fn want ->
      Enum.find_value(entries, fn {label, value} -> label == want && link_in(value) end)
    end)
  end

  defp link_in(value) do
    href = Regex.run(~r/href\s*=\s*["']([^"']+)["']/i, value, capture: :all_but_first)
    bare = Regex.run(~r{https?://[^\s<>"']+}, value)
    web_url(List.first(href || bare || []))
  end

  defp holding(json) do
    entries = metadata(json)

    Enum.find_value(@holding_labels, fn want ->
      Enum.find_value(entries, fn {label, value} -> label == want && name(value) end)
    end) || provider(json)
  end

  defp provider(json) do
    json["provider"]
    |> List.wrap()
    |> Enum.find_value(fn
      %{"label" => l} -> name(text(l))
      _ -> nil
    end)
  end

  # [{lowercased label, value as text}]
  defp metadata(json) do
    for %{"label" => l, "value" => v} <- List.wrap(json["metadata"]) do
      {l |> text() |> String.trim() |> String.downcase(), text(v)}
    end
  end

  # a IIIF value (a string, a list, `{"@value"}`, a language map) as text
  defp text(nil), do: ""
  defp text(s) when is_binary(s), do: s

  defp text(l) when is_list(l),
    do: l |> Enum.map(&text/1) |> Enum.reject(&(&1 == "")) |> Enum.join("; ")

  defp text(%{"@value" => v}), do: text(v)
  defp text(%{} = langs), do: langs |> Map.values() |> List.first() |> text()
  defp text(other), do: to_string(other)

  # a name to show: without markup; nil when empty, absurdly long, or a code
  # rather than a name (Yale's Repository can be "inter")
  defp name(value) do
    s = value |> String.replace(~r/<[^>]*>/, "") |> String.trim()
    if s != "" and String.length(s) <= 200 and not (s =~ ~r/^[[:lower:][:digit:]_.-]+$/u), do: s
  end

  defp web_url(url) when is_binary(url) do
    url = url |> String.trim() |> String.replace("&amp;", "&")

    case URI.new(url) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        if byte_size(url) <= 2000, do: url

      _ ->
        nil
    end
  end

  defp web_url(_), do: nil

  @doc "Set `item_id`'s homepage and holding from its source manifest's JSON."
  def update_item(item_id, json) do
    %{homepage: homepage, holding: holding} = of(json)

    from(i in Item, where: i.id == ^item_id)
    |> Repo.update_all(set: [homepage: homepage, holding: holding])

    :ok
  end

  @doc """
  Fill in every item's homepage and holding from its stored source manifest
  (`GlamScribe.IIIF.ManifestStore`), fetching nothing: an item without one
  keeps what it has. Returns how many items were read.
  """
  def refill_from_stored do
    ids = Repo.all(from m in ItemManifest, select: m.item_id, order_by: m.item_id)

    # (one removed meanwhile is skipped; a body that isn't JSON sets nothing)
    for id <- ids,
        %ItemManifest{body_gz: gz} <- [ManifestStore.get(id)],
        do: update_item(id, gz |> :zlib.gunzip() |> Jason.decode() |> ok())

    length(ids)
  end

  defp ok({:ok, json}), do: json
  defp ok(_), do: nil
end
