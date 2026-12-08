defmodule GlamScribeWeb.ErrorHTMLTest do
  use GlamScribeWeb.ConnCase, async: true

  # Bring render_to_string/4 for testing custom views
  import Phoenix.Template, only: [render_to_string: 4]

  test "renders a styled 404 page with a way back to the library" do
    html = render_to_string(GlamScribeWeb.ErrorHTML, "404", "html", [])
    doc = LazyHTML.from_document(html)

    assert doc |> LazyHTML.query(~s(#error-page[data-status="404"])) |> Enum.count() == 1
    assert doc |> LazyHTML.query(~s(#error-library-link[href="/"])) |> Enum.count() == 1
    assert html =~ "We can&#39;t find that page"
  end

  test "renders a styled 500 page" do
    html = render_to_string(GlamScribeWeb.ErrorHTML, "500", "html", [])
    doc = LazyHTML.from_document(html)

    assert doc |> LazyHTML.query(~s(#error-page[data-status="500"])) |> Enum.count() == 1
    assert html =~ "Something went wrong on our side"
  end

  test "other statuses get the plain status message" do
    assert render_to_string(GlamScribeWeb.ErrorHTML, "403", "html", []) == "Forbidden"
  end
end
