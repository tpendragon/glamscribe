defmodule GlamScribeWeb.Api.WorkController do
  @moduledoc """
  Volunteer worker API (see `GlamScribe.Volunteer`).

      POST /api/v1/leases               -> 200 unit | 204 no work
        body:
          {"pipelines": ["chandra-page", ...],  routed pipelines this worker hosts
           "tasks": ["route", "ocr"],           default ["ocr"]
           "scripts": ["latin"],                (optional) writing systems it reads
           "item_id": "...",                    (optional)
           "institutions": ["princeton.edu"],   (optional) only these institutions'
                                                items, in queue order; absent/[]: any
           "avoid_hosts": ["iiif.x.edu"]}       (optional) image hosts it can't reach
                                                for now: other pages meanwhile
        Self-registered (browser) tokens only get pages for browser
        pipelines; admin-issued tokens may also get the others.
        unit: {"task": "ocr" | "route", "page_id", "image_service", "route", ...}

      GET /api/v1/demand                -> {"to_route": n, "sorters": n,
                                            "pipelines": [{"pipeline", "waiting", "hosts"}]}
        ?institutions=princeton.edu,yale.edu   (optional) counts for those only

      Institution domains that aren't approved are ignored (a preference
      naming none of ours means no work: 204); a malformed list is a 422
      {"error": "invalid_institutions"}.

      POST /api/v1/leases/:page_id      -> 201 | 403 | 404 | 409 | 422
        OCR result:   {"text": "...", "regions": [...], "pipeline": "<the route's pipeline>",
                       "provenance": {...}}
          (the caller must hold the page's lease; see Volunteer.submit/4 and
           GlamScribe.Volunteer.Submission for the checks and field types)
          201 {"id", "status": "accepted" | "submitted"}
          409 {"error": "not_leased" | "lease_expired" | "already_settled" | "unrouted"}
          403 {"error": "pipeline_not_allowed"}   browser-only token, non-browser route
          422 {"error": "pipeline_mismatch"} | {"error": "invalid_submission", "details": {...}}
          422 {"error": "degenerate_reading", "id"}  no letter or digit (a GPU computing NaN
              reads every page as "!"): kept as rejected, the page offered to others
        route result: {"task": "route", "raw": {...}} or
                      {"task": "route", "classification": {"scripts", "material", "layout",
                                                           "has_text", "rotate", ...}}
          201 {"status": "routed" | "proposed", "pipeline"}  ("proposed": an untrusted
              "none" waiting for a second router)

      Unknown tokens get 401, suspended ones 403; malformed lease bodies 422.

      A worker holds at most a few live leases (`Volunteer.max_leases/1`;
      a new lease releases its oldest others) and is granted at most
      `Volunteer.leases_per_hour/1` per hour; past that, and past the
      per-token / per-IP request limits (`GlamScribeWeb.Plugs.RateLimit`),
      the answer is 429 {"error": "rate_limited", "retry_after": s} with a
      `Retry-After` header (seconds).
  """
  use GlamScribeWeb, :controller

  alias GlamScribe.Volunteer
  alias GlamScribe.Volunteer.Submission

  def lease(conn, params) do
    with {:ok, opts} <- lease_opts(params) do
      opts = Keyword.put(opts, :browser_only, not conn.assigns.worker_cli?)

      case Volunteer.lease(conn.assigns.worker, opts) do
        {:ok, unit} -> json(conn, unit)
        :none -> send_resp(conn, 204, "")
        {:error, {:rate_limited, secs}} -> GlamScribeWeb.Plugs.RateLimit.too_many(conn, secs)
      end
    else
      {:error, field} ->
        conn |> put_status(422) |> json(%{error: "invalid_#{field}"})
    end
  end

  @max_list 32

  # lease bodies are small and typed: anything else is a 422
  defp lease_opts(params) do
    with {:ok, item_id} <- optional_string(params["item_id"], :item_id),
         {:ok, scripts} <- string_list(params["scripts"], :scripts, nil),
         # a worker that doesn't say what it hosts gets no reading work
         {:ok, pipelines} <- string_list(params["pipelines"], :pipelines, []),
         {:ok, tasks} <- string_list(params["tasks"], :tasks, ["ocr"]),
         {:ok, institutions} <- string_list(params["institutions"], :institutions, nil),
         {:ok, avoid_hosts} <- string_list(params["avoid_hosts"], :avoid_hosts, nil) do
      {:ok,
       [
         item_id: item_id,
         scripts: scripts,
         pipelines: pipelines,
         tasks: tasks,
         institutions: institutions,
         avoid_hosts: avoid_hosts && Enum.filter(avoid_hosts, &host?/1)
       ]}
    end
  end

  # a bare host name (it goes into a LIKE pattern)
  defp host?(h), do: Regex.match?(~r/^[a-z0-9.-]+$/i, h)

  defp optional_string(nil, _), do: {:ok, nil}
  defp optional_string(s, _) when is_binary(s) and byte_size(s) <= 200, do: {:ok, s}
  defp optional_string(_, field), do: {:error, field}

  defp string_list(nil, _, default), do: {:ok, default}

  defp string_list(list, field, _) when is_list(list) do
    if length(list) <= @max_list and Enum.all?(list, &(is_binary(&1) and byte_size(&1) <= 64)),
      do: {:ok, list},
      else: {:error, field}
  end

  defp string_list(_, field, _), do: {:error, field}

  # browser-only tokens see browser pipelines and a count of the rest
  def demand(conn, params) do
    case demand_institutions(params["institutions"]) do
      {:ok, institutions} ->
        demand = Volunteer.demand(DateTime.utc_now(), institutions: institutions)

        if conn.assigns.worker_cli?,
          do: json(conn, demand),
          else: json(conn, Volunteer.public_demand(demand))

      {:error, field} ->
        conn |> put_status(422) |> json(%{error: "invalid_#{field}"})
    end
  end

  # ?institutions=a.edu,b.edu (or institutions[]=a.edu&institutions[]=b.edu)
  defp demand_institutions(s) when is_binary(s),
    do: string_list(String.split(s, ",", trim: true), :institutions, nil)

  defp demand_institutions(other), do: string_list(other, :institutions, nil)

  def submit(conn, %{"page_id" => page_id, "task" => "route"} = params) do
    opts = [browser_only: not conn.assigns.worker_cli?]

    # raw model outputs (current workers) or a classification (older ones)
    submit_route =
      case params do
        %{"raw" => raw} -> &Volunteer.submit_route_raw(&1, &2, raw, opts)
        _ -> &Volunteer.submit_route(&1, &2, params["classification"], opts)
      end

    with {:ok, id} <- parse_id(page_id),
         {:ok, route} <- submit_route.(conn.assigns.worker, id) do
      conn
      |> put_status(201)
      |> json(%{status: route["status"], pipeline: route["pipeline"]})
    else
      error -> error_response(conn, error)
    end
  end

  def submit(conn, %{"page_id" => page_id} = params) do
    attrs = Map.take(params, ~w(text regions pipeline provenance))
    opts = [browser_only: not conn.assigns.worker_cli?]

    with {:ok, id} <- parse_id(page_id),
         {:ok, c} <- Volunteer.submit(conn.assigns.worker, id, attrs, opts) do
      respond_submitted(conn, c)
    else
      error -> error_response(conn, error)
    end
  end

  # a degenerate reading ("!" from a GPU computing NaN) was kept as
  # rejected and the page offered to others
  defp respond_submitted(conn, %{status: "rejected", id: id}),
    do: conn |> put_status(422) |> json(%{error: "degenerate_reading", id: id})

  defp respond_submitted(conn, c) do
    # a gold (hidden test) page reports like any fresh submission
    status = if c.status == "gold", do: "submitted", else: c.status
    conn |> put_status(201) |> json(%{id: c.id, status: status})
  end

  defp parse_id(s) do
    case Integer.parse(s) do
      {id, ""} when id > 0 and id < 9_223_372_036_854_775_807 -> {:ok, id}
      _ -> :error
    end
  end

  @conflicts [:not_leased, :lease_expired, :already_settled, :already_routed] ++
               [:not_workable, :unrouted]

  defp error_response(conn, :error), do: error_response(conn, {:error, :not_found})

  defp error_response(conn, {:error, :not_found}),
    do: conn |> put_status(404) |> json(%{error: "not_found"})

  defp error_response(conn, {:error, r}) when r in @conflicts,
    do: conn |> put_status(409) |> json(%{error: r})

  defp error_response(conn, {:error, :pipeline_not_allowed}),
    do: conn |> put_status(403) |> json(%{error: "pipeline_not_allowed"})

  defp error_response(conn, {:error, r}) when r in [:pipeline_mismatch, :invalid_classification],
    do: conn |> put_status(422) |> json(%{error: r})

  defp error_response(conn, {:error, %Ecto.Changeset{} = cs}),
    do:
      conn
      |> put_status(422)
      |> json(%{error: "invalid_submission", details: Submission.errors(cs)})
end
