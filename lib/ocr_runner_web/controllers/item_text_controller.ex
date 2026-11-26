defmodule OcrRunnerWeb.ItemTextController do
  use OcrRunnerWeb, :controller

  alias OcrRunner.Library

  def show(conn, %{"id" => id}) do
    item = Library.get_item_summary!(id)

    conn
    |> put_resp_content_type("text/plain", "utf-8")
    |> put_resp_header("content-disposition", ~s(attachment; filename="#{item.id}.txt"))
    |> send_resp(200, Library.item_text(item.id))
  end
end
