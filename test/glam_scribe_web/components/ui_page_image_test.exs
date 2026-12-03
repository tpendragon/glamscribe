defmodule GlamScribeWeb.UIPageImageTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  defp src(attrs) do
    render_component(
      &GlamScribeWeb.UI.page_image/1,
      Map.merge(%{id: "p", image_service: "s"}, attrs)
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#p img")
    |> LazyHTML.attribute("src")
  end

  test "a small image is asked for at its own size, not upscaled" do
    # TAMU 403s upscaled requests, which left the viewer blank.
    assert src(%{width: 261, height: 868}) == ["s/full/!868,868/0/default.jpg"]
  end

  test "a big image is asked for at the display size" do
    assert src(%{width: 3000, height: 4000}) == ["s/full/!1600,1600/0/default.jpg"]
  end

  test "unknown dimensions fall back to the display size" do
    assert src(%{width: nil, height: nil}) == ["s/full/!1600,1600/0/default.jpg"]
  end
end
