defmodule OcrRunnerWeb.Api.DatasetController do
  @moduledoc """
  The first dataset endpoint, kept so old links work:

      GET /api/v1/items/:id/pages.jsonl  →  301 /items/:id/pages.jsonl

  It used to serve `ocr_runner.page/1`, whose provenance included the
  volunteer's name; the redirect target serves `ocr_runner.page/2`
  (`OcrRunner.Dataset`), which doesn't.
  """
  use OcrRunnerWeb, :controller

  def pages(conn, %{"id" => id}) do
    conn
    |> put_status(:moved_permanently)
    |> redirect(to: ~p"/items/#{id}/pages.jsonl")
  end
end
