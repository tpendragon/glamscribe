defmodule GlamScribeWeb.Api.ManifestRequestController do
  @moduledoc """
  The `/request` form as JSON (see `GlamScribe.ManifestRequests`): anyone may
  ask for a IIIF manifest from a library, archive or museum to be queued, with the
  same checks and limits as the form. No token is needed; an admin-issued
  (command-line) token, sent as `Authorization: Bearer <token>`, lifts the
  limit to `:trusted_per_hour` (default 500) for that token. Other valid
  tokens change nothing; an unknown one is a 401, a suspended one a 403.

      POST /api/v1/manifest_requests      -> 201 | 422 | 429
        body: {"url": "https://<host>/.../manifest.json",
               "note": "...",               (optional) for the admins
               "email": "..."}              (optional) for the admins
        201 a request (below). Asking again for a URL that is still waiting
            returns its request.
        422 {"error": "invalid_request", "details": {"url": ["..."], ...}}
        429 {"error": "rate_limited", "retry_after": secs}  (+ Retry-After)
            (`:per_ip_per_hour` new requests per address, default 10)

      GET /api/v1/manifest_requests/:id   -> 200 a request | 404

      a request:
        {"id", "url",
         "status": "pending" | "queued" | "collection" | "failed" | "rejected",
         "error": nil | "...",
         "institution": {"domain", "name", "status": "pending" | "approved" | ...},
         "item": nil | {"id", "label", "url"},
         "label": nil | the collection's title,
         "members": nil | {"queued": n, "pending": n, ...}  (a collection's),
         "parent": nil | the status_url of the collection it's a member of,
         "collection": nil | {"slug", "title", "url"}  (a collection's, in the library),
         "status_url", "page_url"}

  A link to a IIIF Collection becomes `"collection"`: each manifest (or
  collection) it lists is requested on its own, with the same checks.

  A request for an institution we haven't approved stays `pending`, and
  nothing is fetched from it, until an admin approves the institution.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.{ManifestRequests, Volunteer}
  alias GlamScribe.Library.ManifestRequest
  alias GlamScribeWeb.{ClientIP, Plugs.RateLimit}

  def create(conn, params) do
    case trusted(conn) do
      {:ok, trusted} -> create(conn, params, trusted)
      {:error, status, error} -> conn |> put_status(status) |> json(%{error: error})
    end
  end

  # the name on an admin-issued token, or nil (no token, or a browser one)
  defp trusted(conn) do
    case get_req_header(conn, "authorization") do
      [] ->
        {:ok, nil}

      ["Bearer " <> token] ->
        case Volunteer.authenticate(String.trim(token)) do
          {:ok, %{name: name, cli?: true}} -> {:ok, name}
          {:ok, _} -> {:ok, nil}
          {:error, :suspended} -> {:error, :forbidden, "suspended"}
          :error -> {:error, :unauthorized, "unauthorized"}
        end

      _ ->
        {:error, :unauthorized, "unauthorized"}
    end
  end

  defp create(conn, params, trusted) do
    attrs = Map.take(params, ~w(url note email))

    case ManifestRequests.create(attrs, ip: ClientIP.get(conn), trusted: trusted) do
      {:ok, req} ->
        conn
        |> put_status(:created)
        |> put_resp_header("location", url(~p"/api/v1/manifest_requests/#{req.public_id}"))
        |> json(present(req))

      {:error, {:rate_limited, secs}} ->
        RateLimit.too_many(conn, secs)

      {:error, %Ecto.Changeset{} = cs} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: "invalid_request", details: errors(cs)})
    end
  end

  def show(conn, %{"id" => id}) do
    case ManifestRequests.get_by_public_id(id) do
      %ManifestRequest{} = req ->
        json(conn, present(req))

      nil ->
        conn |> put_status(:not_found) |> json(%{error: "not_found"})
    end
  end

  defp present(req) do
    %{
      id: req.public_id,
      url: req.url,
      status: req.status,
      error: req.error,
      institution: %{
        domain: req.institution.domain,
        name: req.institution.name,
        status: req.institution.status
      },
      item:
        req.item && %{id: req.item.id, label: req.item.label, url: url(~p"/items/#{req.item.id}")},
      # a IIIF Collection: its title, and how many of its members (each a
      # request of its own) are in each status
      label: req.label,
      members: if(req.status == "collection", do: members(req)),
      parent: req.parent && url(~p"/api/v1/manifest_requests/#{req.parent.public_id}"),
      # its collection in the library
      collection: collection(req.collection),
      status_url: url(~p"/api/v1/manifest_requests/#{req.public_id}"),
      page_url: url(~p"/request/#{req.public_id}")
    }
  end

  defp collection(%GlamScribe.Library.Collection{} = c),
    do: %{slug: c.slug, title: c.title, url: url(~p"/?#{[collection: c.slug]}")}

  defp collection(_), do: nil

  defp members(req), do: Map.get(ManifestRequests.child_counts([req.id]), req.id, %{})

  defp errors(cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc ->
        String.replace(acc, "%{#{k}}", fn _ -> to_string(v) end)
      end)
    end)
  end
end
