defmodule GlamScribe.GreekOrthographyTest do
  use ExUnit.Case, async: true
  alias GlamScribe.GreekOrthography, as: G

  doctest GlamScribe.GreekOrthography

  test "the catalog's title marks and date decide, polytonic winning ties" do
    # polytonic marks in the title, whatever the date
    assert G.of(%{"Title" => "Ἡ Καθημερινή", "Date Created" => "1995"}) == "polytonic"
    # before the 1982 reform: a range counts from its start, even under a monotonic title
    assert G.of(%{"Title" => "Να σταματήσουν οι εκτελέσεις", "Date Created" => "1980-1986"}) ==
             "polytonic"

    assert G.of(%{"Title" => "Σε ζητήματα ψήφου", "Date Created" => "1998"}) == "monotonic"
    assert G.of(%{"Title" => "Ephēmeris", "Date" => "[ca. 1990]"}) == "monotonic"
    # list values, as raw IIIF metadata comes
    assert G.of(%{"Title" => ["Hē perithalpsis"], "Date" => ["1909"]}) == "polytonic"
  end

  test "Ancient Greek is polytonic; with no signal it's unknown" do
    assert G.of(%{}, "Greek, Ancient (to 1453)") == "polytonic"
    assert G.of(%{"Title" => "Historika meletēmata"}, "Greek, Modern (1453-)") == nil
    assert G.of(nil) == nil
  end

  test "years are read from the usual date fields" do
    assert G.year(%{"Date" => "c1884."}) == 1884
    assert G.year(%{"Date Created" => "1980-1986"}) == 1980
    assert G.year(%{"Date" => "n.d."}) == nil
  end
end
