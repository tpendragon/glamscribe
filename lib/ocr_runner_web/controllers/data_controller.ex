defmodule OcrRunnerWeb.DataController do
  @moduledoc "The public data documentation page (`/data`)."
  use OcrRunnerWeb, :controller

  def show(conn, _params) do
    render(conn, :show, page_title: "Data & downloads")
  end
end
