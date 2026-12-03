defmodule GlamScribeWeb.Api.ManifestRequestController do
  @moduledoc """
  The `/request` form as JSON (see `GlamScribe.ManifestRequests`): anyone may
  ask for a IIIF manifest from a university library to be queued, with the
  same checks and limits as the form. No token is needed.

      POST /api/v1/manifest_requests      -> 201 | 422 | 429
        body: {"url": "https://<host>.edu/.../manifest.json",
               "note": "...",               (optional) for the admins
               "email": "..."}              (optional) for the admins
        201 a request (below). Asking again for a URL that is still waiting
            returns its request.
        422 {"error": "invalid_request", "details": {"url": ["..."], ...}}
        429 {"error": "rate_limited", "retry_after": secs}  (+ Retry-After)
            (`:per_ip_per_hour` new requests per address, default 10)

      GET /api/v1/manifest_requests/:id   -> 200 a request | 404

      a request:
        {"id", "url", "status": "pending" | "queued" | "failed" | "rejected",
         "error": nil | "...",
         "institution": {"domain", "name", "status": "pending" | "approved" | ...},
         "item": nil | {"id", "label", "url"},
         "status_url", "page_url"}

  A request for an institution we haven't approved stays `pending`, and
  nothing is fetched from it, until an admin approves the institution.
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.ManifestRequests
  alias GlamScribe.Library.ManifestRequest
  alias GlamScribeWeb.{ClientIP, Plugs.RateLimit}

  def create(conn, params) do
    attrs = Map.take(params, ~w(url note email))

    case ManifestRequests.create(attrs, ip: ClientIP.get(conn)) do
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
      status_url: url(~p"/api/v1/manifest_requests/#{req.public_id}"),
      page_url: url(~p"/request/#{req.public_id}")
    }
  end

  defp errors(cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {k, v}, acc ->
        String.replace(acc, "%{#{k}}", fn _ -> to_string(v) end)
      end)
    end)
  end
end
