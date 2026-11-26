defmodule OcrRunnerWeb.Api.DatasetController do
  @moduledoc """
  Public, read-only access to results: one JSON object per finished page
  (JSON Lines), with regions and provenance — the dataset format.

      GET /api/v1/items/:id/pages.jsonl
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.Dataset

  def pages(conn, %{"id" => id}) do
    case Dataset.item_records(id) do
      nil ->
        conn |> put_status(404) |> json(%{error: "not_found"})

      records ->
        body = Enum.map_join(records, "", &(Jason.encode!(&1) <> "\n"))

        conn
        |> put_resp_content_type("application/x-ndjson", "utf-8")
        |> send_resp(200, body)
    end
  end
end
