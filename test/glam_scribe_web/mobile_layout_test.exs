defmodule GlamScribeWeb.MobileLayoutTest do
  @moduledoc """
  Pages must never scroll sideways on a phone. ExUnit can't lay pages out,
  so this guards the two template patterns that did it (found measuring
  every page at 320 and 412 px wide in a headless phone browser):

    * a grid with columns only from a breakpoint up (`lg:grid-cols-…`): below
      it, its one implicit column grows to its widest unbreakable content;
    * a horizontal scroller (`overflow-x-auto`) that isn't positioned: an
      absolutely positioned child (`sr-only` labels in table headers)
      escapes it and widens the page.
  """
  use ExUnit.Case, async: true

  @templates Path.wildcard(Path.expand("../../lib/glam_scribe_web/**/*.ex", __DIR__))

  defp classes do
    for file <- @templates,
        [_, c] <- Regex.scan(~r/class="([^"]*)"/, File.read!(file)),
        do: {Path.relative_to_cwd(file), String.split(c)}
  end

  test "grids with breakpoint columns have a shrinkable base column" do
    bad =
      for {file, toks} <- classes(),
          "grid" in toks,
          Enum.any?(toks, &Regex.match?(~r/^(sm|md|lg|xl):grid-cols-/, &1)),
          not Enum.any?(toks, &String.starts_with?(&1, "grid-cols-")),
          do: {file, Enum.join(toks, " ")}

    assert bad == [], "add grid-cols-[minmax(0,1fr)]: #{inspect(bad)}"
  end

  test "horizontal scrollers contain their positioned children" do
    bad =
      for {file, toks} <- classes(),
          "overflow-x-auto" in toks,
          not Enum.any?(toks, &(&1 in ~w(relative absolute fixed sticky))),
          do: {file, Enum.join(toks, " ")}

    assert bad == [], "add relative: #{inspect(bad)}"
  end

  test "tables scroll inside their own box" do
    checked =
      for file <- @templates,
          [before] <-
            Regex.scan(~r/((?:.*\n){2})\s*<table/, File.read!(file), capture: :all_but_first) do
        assert before =~ "overflow-x-auto",
               "#{Path.relative_to_cwd(file)}: a <table> outside an overflow-x-auto box"
      end

    assert length(checked) >= 10
  end
end
