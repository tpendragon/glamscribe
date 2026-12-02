defmodule GlamScribe.Router do
  @moduledoc """
  An item's route from its catalog record: the language's expected scripts
  and reading direction (hints for its pages). The pipeline is `"auto"`:
  each page is routed when a volunteer leases it (`GlamScribe.PageRouter`).
  """

  alias GlamScribe.Quality

  def route_item(manifest) do
    md = manifest.metadata || %{}
    lang = md["Language"] || md["language"]
    scripts = Quality.scripts_for_language(lang)

    %{
      pipeline: "auto",
      language: lang,
      expected_scripts: scripts,
      direction: direction(scripts),
      reason: "rules v0 (language=#{inspect(lang)})"
    }
  end

  def page_hints(item) do
    r = item.route || %{}

    %{
      expected_scripts:
        (r["expected_scripts"] || nil) &&
          GlamScribe.Scripts.parse(r["expected_scripts"]),
      direction: r["direction"] || "ltr"
    }
  end

  # Chinese and Japanese read in vertical columns, right to left, whatever
  # the manifest's viewingDirection says
  defp direction(scripts) when scripts in [[:han], [:han, :kana]], do: "vertical_rtl"
  defp direction(scripts) when scripts in [[:arabic], [:hebrew]], do: "rtl"
  defp direction(_scripts), do: "ltr"
end
