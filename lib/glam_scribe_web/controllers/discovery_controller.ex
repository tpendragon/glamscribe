defmodule GlamScribeWeb.DiscoveryController do
  @moduledoc """
  IIIF Change Discovery 1.0 (https://iiif.io/api/discovery/1.0/): which
  items' OCR changed, and when, so a library can harvest only what is new
  (`GlamScribe.Discovery`; documented at /data):

      GET /iiif/discovery/collection.json                       OrderedCollection
      GET /iiif/discovery/page/:n.json                          its page n (0-based)
      GET /iiif/discovery/institutions/:domain/collection.json  one approved institution's
      GET /iiif/discovery/institutions/:domain/page/:n.json     items only

  Each activity is a `Create` or `Update` of our forked manifest, with the
  source manifest as its `canonical` and `seeAlso`, so a harvester can match
  its own records. Pages hold `GlamScribe.Discovery.page_size/0` activities,
  oldest first; a page past the last, or an unknown or unapproved domain,
  is a 404.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.Discovery
  alias GlamScribeWeb.{DataLinks, DownloadController}

  @context "http://iiif.io/api/discovery/1/context.json"
  @type_header ~s(application/ld+json; profile="#{@context}")

  def collection(conn, params) do
    with_scope(conn, params, fn scope ->
      total = Discovery.count(scope)
      last = Discovery.page_count(total) - 1

      send_ld(conn, %{
        "@context" => @context,
        "id" => collection_url(scope),
        "type" => "OrderedCollection",
        "totalItems" => total,
        "first" => page_ref(scope, 0),
        "last" => page_ref(scope, last)
      })
    end)
  end

  def page(conn, %{"page" => page} = params) do
    with_scope(conn, params, fn scope ->
      size = Discovery.page_size()
      last = Discovery.page_count(Discovery.count(scope), size) - 1

      case Integer.parse(page) do
        {n, ".json"} when n >= 0 and n <= last ->
          send_ld(
            conn,
            %{
              "@context" => @context,
              "id" => page_url(scope, n),
              "type" => "OrderedCollectionPage",
              "partOf" => %{"id" => collection_url(scope), "type" => "OrderedCollection"},
              "startIndex" => n * size,
              "orderedItems" => scope |> Discovery.page(n, size) |> Enum.map(&activity/1)
            }
            |> put_link("prev", n > 0 && page_ref(scope, n - 1))
            |> put_link("next", n < last && page_ref(scope, n + 1))
          )

        _ ->
          DownloadController.not_found(conn)
      end
    end)
  end

  defp with_scope(conn, %{"domain" => domain}, fun) do
    case Discovery.institution(domain) do
      nil -> DownloadController.not_found(conn)
      institution -> fun.(institution)
    end
  end

  defp with_scope(_conn, _params, fun), do: fun.(:all)

  defp activity(%{id: id, manifest_url: source, type: type, end_time: at}) do
    %{
      "type" => type,
      "object" => %{
        "id" => DataLinks.manifest(id),
        "type" => "Manifest",
        "canonical" => source,
        "seeAlso" => [
          %{
            "id" => source,
            "type" => "Dataset",
            "label" => %{"en" => ["Source IIIF manifest"]},
            "format" => "application/ld+json"
          },
          %{
            "id" => url(~p"/items/#{id}/pages.jsonl"),
            "type" => "Dataset",
            "label" => %{"en" => ["OCR records (JSON Lines, glam_scribe.page/2)"]},
            "format" => "application/x-ndjson",
            "profile" => GlamScribeWeb.Endpoint.url() <> "/schema/glam_scribe.page.v2.json"
          }
        ]
      },
      "endTime" => DateTime.to_iso8601(at)
    }
  end

  defp put_link(map, _key, false), do: map
  defp put_link(map, key, ref), do: Map.put(map, key, ref)

  defp page_ref(scope, n), do: %{"id" => page_url(scope, n), "type" => "OrderedCollectionPage"}

  defp collection_url(:all), do: url(~p"/iiif/discovery/collection.json")

  defp collection_url(i),
    do: url(~p"/iiif/discovery/institutions/#{i.domain}/collection.json")

  defp page_url(:all, n), do: url(~p"/iiif/discovery/page/#{"#{n}.json"}")

  defp page_url(i, n),
    do: url(~p"/iiif/discovery/institutions/#{i.domain}/page/#{"#{n}.json"}")

  defp send_ld(conn, body) do
    conn
    |> put_resp_content_type(@type_header, nil)
    |> send_resp(200, Jason.encode!(body))
  end
end
