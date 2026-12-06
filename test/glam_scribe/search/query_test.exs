defmodule GlamScribe.Search.QueryTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Search.Query

  doctest Query

  test "words and quoted phrases, folded" do
    assert Query.parse("Παράγραφος") == [%{text: "παραγραφοσ", exact?: false}]
    assert Query.parse(~s("Δεύτερη παράγραφος")) == [%{text: "δευτερη παραγραφοσ", exact?: true}]
  end

  test "an unclosed quote is a word; punctuation-only and short terms are dropped" do
    assert Query.parse(~s("hello)) == [%{text: "hello", exact?: false}]
    assert Query.parse("!!! - a") == []
    assert Query.parse("東") == [%{text: "东", exact?: false}]
    assert Query.parse("") == []
    assert Query.parse(nil) == []
  end

  test "at most 8 terms, duplicates once, at most 200 characters" do
    assert length(Query.parse(Enum.map_join(1..20, " ", &"word#{&1}"))) == 8
    assert Query.parse("same SAME Same") == [%{text: "same", exact?: false}]

    assert Query.parse(String.duplicate("a", 500)) == [
             %{text: String.duplicate("a", 200), exact?: false}
           ]
  end

  test "a query's bytes are capped too, at a character's edge" do
    # one character carrying thousands of combining marks
    q = "a" <> String.duplicate("\u0301", 3000) <> " word"
    assert Query.parse(q) == []

    assert [%{text: t}] = Query.parse(String.duplicate("é", 600))
    assert String.length(t) == 200
  end
end
