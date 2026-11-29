defmodule OcrRunnerWeb.Api.WorkController do
  @moduledoc """
  Volunteer worker API (see `OcrRunner.Volunteer`).

      POST /api/v1/leases               -> 200 unit | 204 no work
        body:
          {"pipelines": ["chandra-page", ...],  routed pipelines this worker hosts
           "tasks": ["route", "ocr"],           default ["ocr"]
           "scripts": ["latin"],                (optional) writing systems it reads
           "item_id": "..."}                    (optional)
        Self-registered (browser) tokens only get pages for browser
        pipelines; admin-issued tokens may also get the others.
        unit: {"task": "ocr" | "route", "page_id", "image_service", "route", ...}

      GET /api/v1/demand                -> {"to_route": n, "sorters": n,
                                            "pipelines": [{"pipeline", "waiting", "hosts"}]}

      POST /api/v1/leases/:page_id      -> 201 | 409 | 422
        OCR result:   {"text": "...", "regions": [...], "pipeline": "auto", "provenance": {...}}
        route result: {"task": "route", "classification": {"scripts", "material", "layout",
                                                           "has_text", "rotate", ...}}
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.Volunteer

  def lease(conn, params) do
    opts = [
      item_id: params["item_id"],
      scripts: if(is_list(params["scripts"]), do: params["scripts"]),
      # a worker that doesn't say what it hosts gets no reading work
      pipelines: if(is_list(params["pipelines"]), do: params["pipelines"], else: []),
      tasks: if(is_list(params["tasks"]), do: params["tasks"], else: ["ocr"]),
      browser_only: not conn.assigns.worker_cli?
    ]

    case Volunteer.lease(conn.assigns.worker, opts) do
      {:ok, unit} -> json(conn, unit)
      :none -> send_resp(conn, 204, "")
      {:error, e} -> conn |> put_status(500) |> json(%{error: inspect(e)})
    end
  end

  # browser-only tokens see browser pipelines and a count of the rest
  def demand(%{assigns: %{worker_cli?: true}} = conn, _params), do: json(conn, Volunteer.demand())
  def demand(conn, _params), do: json(conn, Volunteer.public_demand(Volunteer.demand()))

  def submit(conn, %{"page_id" => page_id, "task" => "route"} = params) do
    # raw model outputs (current workers) or a classification (older ones)
    submit_route =
      case params do
        %{"raw" => raw} -> &Volunteer.submit_route_raw(&1, &2, raw)
        _ -> &Volunteer.submit_route(&1, &2, params["classification"])
      end

    with {id, ""} <- Integer.parse(page_id),
         {:ok, route} <- submit_route.(conn.assigns.worker, id) do
      conn
      |> put_status(201)
      |> json(%{status: "routed", pipeline: route["pipeline"]})
    else
      :error ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      {:error, :invalid_classification} ->
        conn |> put_status(422) |> json(%{error: "invalid_classification"})

      {:error, r} ->
        conn |> put_status(409) |> json(%{error: r})
    end
  end

  def submit(conn, %{"page_id" => page_id} = params) do
    attrs = Map.take(params, ~w(text regions pipeline provenance))

    with {id, ""} <- Integer.parse(page_id),
         {:ok, c} <- Volunteer.submit(conn.assigns.worker, id, attrs) do
      # a gold (hidden test) page reports like any fresh submission
      status = if c.status == "gold", do: "submitted", else: c.status
      conn |> put_status(201) |> json(%{id: c.id, status: status})
    else
      :error ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      {:error, r} when r in [:not_leased, :already_settled] ->
        conn |> put_status(409) |> json(%{error: r})

      {:error, %Ecto.Changeset{} = cs} ->
        conn |> put_status(422) |> json(%{error: errors(cs)})
    end
  end

  defp errors(cs) do
    Ecto.Changeset.traverse_errors(cs, fn {msg, _} -> msg end)
  end
end
