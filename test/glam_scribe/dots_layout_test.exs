defmodule GlamScribe.DotsLayoutTest do
  use ExUnit.Case, async: true
  alias GlamScribe.DotsLayout

  @answer ~S"""
  [{"bbox": [10, 10, 500, 40], "category": "Title", "text": "# 全椒县档案馆"},
   {"bbox": [10, 50, 500, 300], "category": "Picture"},
   {"bbox": [10, 310, 500, 600], "category": "Table", "text": "<table><tr><td>全宗号</td><td>名称</td></tr><tr><td>10</td><td>县贫协</td></tr></table>"},
   {"bbox": [10, 610, 500, 640], "category": "Text", "text": "A **bold** \"quoted\" line"}]
  """

  test "joins element texts in order, tables as text rows, without pictures or markdown" do
    assert DotsLayout.to_text(@answer) ==
             "全椒县档案馆\n\n全宗号 | 名称 |\n\n10 | 县贫协 |\n\nA bold \"quoted\" line"
  end

  test "accepts a fenced answer" do
    assert DotsLayout.to_text("```json\n" <> @answer <> "\n```") =~ "县贫协"
  end

  test "salvages the complete elements of an answer cut off by the token limit" do
    cut = String.slice(@answer, 0, String.length(@answer) - 20)
    assert {:error, _} = Jason.decode(cut)
    text = DotsLayout.to_text(cut)
    assert text =~ "全椒县档案馆"
    assert text =~ "县贫协"
    refute text =~ "bold"
  end

  test "an answer that isn't JSON is kept as it is; broken JSON gives nothing" do
    assert DotsLayout.to_text("  Plain transcription\n") == "Plain transcription"
    assert DotsLayout.to_text("[{\"bbox\": [1, 2") == ""
  end

  test "a single element object counts; elements without text add nothing" do
    one = ~s({"bbox": [0, 0, 1, 1], "category": "Text", "text": "Only one"})
    assert DotsLayout.to_text(one) == "Only one"

    no_text = ~s([{"bbox": [0, 0, 1, 1], "category": "Text"}, {"category": "Text", "text": "b"}])
    assert DotsLayout.to_text(no_text) == "b"
  end
end
