defmodule GlamScribeWeb.DataController do
  @moduledoc "The public data documentation page (`/data`)."
  use GlamScribeWeb, :controller

  def show(conn, _params) do
    render(conn, :show, page_title: "Data and downloads")
  end
end
