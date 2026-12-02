defmodule GlamScribeWeb.ModelsLiveTest do
  use GlamScribeWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  test "explains each model with its source, size and how we run it", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/models")
    assert has_element?(view, "#model-nemotron-page", "NVIDIA Nemotron 3.5 Parse")

    assert has_element?(
             view,
             "#model-nemotron-page a[href='https://huggingface.co/nvidia/Nemotron-3.5-Parse']"
           )

    assert has_element?(view, "#model-genizah-v21b", "Cairo Genizah")
    assert has_element?(view, "#model-browser-lighton3-1b", "volunteers' browsers")
    assert has_element?(view, "#model-qwen35-4b-chandra", "re-read by Chandra 2")
  end

  test "source links: Hugging Face repos, GitHub paths, or none" do
    alias GlamScribeWeb.ModelsLive
    assert ModelsLive.source_link("org/model (q4)") == "https://huggingface.co/org/model"
    assert ModelsLive.source_link("github.com/org/repo") == "https://github.com/org/repo"
    assert ModelsLive.source_link("trained in-house") == nil
  end

  test "pipeline labels elsewhere link to their entry", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/evals/routing")
    assert has_element?(view, "a[href='/models']")

    html = render_component(&GlamScribeWeb.UI.pipeline/1, id: "nemotron-page")
    a = html |> LazyHTML.from_fragment() |> LazyHTML.query("a")
    assert LazyHTML.attribute(a, "href") == ["/models#model-nemotron-page"]
    assert [title] = LazyHTML.attribute(a, "title")
    assert title =~ "NVIDIA Nemotron 3.5 Parse"
    assert LazyHTML.text(a) =~ "Nemotron Parse"
  end
end
