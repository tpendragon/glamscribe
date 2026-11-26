defmodule OcrRunner.Router do
  @moduledoc """
  Chooses a pipeline for an item (and language hints for its pages).

  v0: rule-based on IIIF metadata (language, format/type). This is the
  slot where the learned page/resource classifier will plug in.
  """

  alias OcrRunner.Quality

  # per-page routing (OcrRunner.PageRouter) unless a rule picks a fixed pipeline
  @default "auto"

  def route_item(manifest) do
    md = manifest.metadata || %{}
    lang = md["Language"] || md["language"]
    scripts = Quality.scripts_for_language(lang)
    type = String.downcase("#{md["Type"]} #{md["Format"]} #{md["Genre"]}")

    pipeline =
      Application.get_env(:ocr_runner, :route_rules, [])
      |> Enum.find_value(@default, fn {pred, p} ->
        if pred.(%{scripts: scripts, type: type, lang: lang}), do: p
      end)

    %{
      pipeline: pipeline,
      language: lang,
      expected_scripts: scripts,
      direction: direction(scripts, manifest.viewing_direction),
      reason: "rules v0 (language=#{inspect(lang)})"
    }
  end

  def page_hints(item) do
    r = item.route || %{}

    %{
      expected_scripts:
        (r["expected_scripts"] || nil) &&
          Enum.map(r["expected_scripts"], &String.to_existing_atom/1),
      direction: r["direction"] || "ltr"
    }
  end

  defp direction(scripts, vd) do
    cond do
      vd == "right-to-left" and scripts in [[:han], [:han, :kana]] -> "vertical_rtl"
      scripts in [[:han], [:han, :kana]] -> "vertical_rtl"
      scripts in [[:arabic], [:hebrew]] -> "rtl"
      true -> "ltr"
    end
  end
end
