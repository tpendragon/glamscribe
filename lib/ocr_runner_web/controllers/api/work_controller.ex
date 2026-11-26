defmodule OcrRunnerWeb.Api.WorkController do
  @moduledoc """
  Volunteer worker API (see `OcrRunner.Volunteer`).

      POST /api/v1/leases               -> 200 unit | 204 no work
      POST /api/v1/leases/:page_id      -> 201 contribution | 409 | 422
        body: {"text": "...", "regions": [...], "pipeline": "auto", "provenance": {...}}
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.Volunteer

  def lease(conn, params) do
    case Volunteer.lease(conn.assigns.worker, item_id: params["item_id"]) do
      {:ok, unit} -> json(conn, unit)
      :none -> send_resp(conn, 204, "")
      {:error, e} -> conn |> put_status(500) |> json(%{error: inspect(e)})
    end
  end

  def submit(conn, %{"page_id" => page_id} = params) do
    attrs = Map.take(params, ~w(text regions pipeline provenance))

    with {id, ""} <- Integer.parse(page_id),
         {:ok, c} <- Volunteer.submit(conn.assigns.worker, id, attrs) do
      conn |> put_status(201) |> json(%{id: c.id, status: c.status})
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
