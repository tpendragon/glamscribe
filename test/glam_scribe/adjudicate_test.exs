defmodule GlamScribe.AdjudicateTest do
  use ExUnit.Case, async: true
  alias GlamScribe.Adjudicate

  test "extracts one span per changed run with context" do
    [s] =
      Adjudicate.spans(
        "on same terms and conditions named within",
        "on the same terms and conditions named herein"
      )
      |> Enum.take(1)

    assert s.gt == "" and s.candidate == "the"
    assert s.before == "on"
    assert s.kind == :words
  end

  test "classifies punctuation/case-only disputes" do
    spans = Adjudicate.spans("thereto, Licensed to sell", "thereto. Licensed to sell")
    assert [%{kind: :punctuation, gt: "thereto,", candidate: "thereto."}] = spans
  end

  test "identical texts have no disputes and ids are sequential" do
    assert Adjudicate.spans("a b c", "a b c") == []
    ids = Adjudicate.spans("a x b y c", "a q b r c") |> Enum.map(& &1.id)
    assert ids == [1, 2]
  end

  test "prompt numbers every dispute and quotes both readings" do
    p =
      Adjudicate.prompt(
        [%{id: 1, gt: "October", candidate: "Nov", before: "Miss.", after: "27"}],
        "diplomatic"
      )

    assert p =~ ~s(1. …Miss. [A: "October" | B: "Nov"] 27…)
    assert p =~ "image is the only authority"
  end

  test "strips markdown code fences around judge JSON" do
    assert Adjudicate.strip_fences("```json\n{\"a\":1}\n```") == ~s({"a":1})
    assert Adjudicate.strip_fences(~s({"a":1})) == ~s({"a":1})
  end
end
