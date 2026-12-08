defmodule GlamScribeWeb.ErrorJSONTest do
  use GlamScribeWeb.ConnCase, async: true

  doctest GlamScribeWeb.ErrorJSON

  test "renders 404 in the API's error envelope" do
    assert GlamScribeWeb.ErrorJSON.render("404.json", %{}) ==
             %{error: "not_found", message: "Not found."}
  end

  test "renders 500" do
    assert GlamScribeWeb.ErrorJSON.render("500.json", %{}) ==
             %{error: "internal_server_error", message: "Internal server error."}
  end
end
