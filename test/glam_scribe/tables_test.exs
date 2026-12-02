defmodule GlamScribe.TablesTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Tables

  describe "extract_rows/1" do
    test "markdown tables: cells split, separator rows dropped" do
      text = """
      | Name | Count | Notes |
      |------|:-----:|------:|
      | foo  | 1,234 | x     |
      | bar  | 5     |       |
      """

      assert Tables.extract_rows(text) == [
               ["Name", "Count", "Notes"],
               ["foo", "1,234", "x"],
               ["bar", "5", ""]
             ]
    end

    test "separator rows without outer pipes are dropped" do
      assert Tables.extract_rows("a | b | c\n--- | --- | ---\n1 | 2 | 3") ==
               [["a", "b", "c"], ["1", "2", "3"]]
    end

    test "pipe rows from HtmlText (trailing ' | ')" do
      assert Tables.extract_rows("x | y | z |") == [["x", "y", "z"]]
    end

    test "2-cell rows ending in a page number are TOC entries" do
      assert Tables.extract_rows("| Introduction ... | 7 |") == [["entry", "Introduction", "7"]]
      assert Tables.extract_rows("| 序言 | （49） |") == [["entry", "序言", "49"]]
      assert Tables.extract_rows("| Foo | (12) |") == [["entry", "Foo", "12"]]
      # not a number: plain cells
      assert Tables.extract_rows("| Foo | bar |") == [["Foo", "bar"]]
      # empty first cell: plain cells
      assert Tables.extract_rows("|  | 12 |") == [["", "12"]]
    end

    test "TOC lines with dot leaders and page-number forms" do
      text = """
      Introduction ........ (49)
      序言（49）
      第一章 阶级成份档案……………… 49
      Chapter 3 12
      Appendix · · · · [101]
      Notes ____ 9
      """

      assert Tables.extract_rows(text) == [
               ["entry", "Introduction", "49"],
               ["entry", "序言", "49"],
               ["entry", "第一章 阶级成份档案", "49"],
               ["entry", "Chapter 3", "12"],
               ["entry", "Appendix", "101"],
               ["entry", "Notes", "9"]
             ]
    end

    test "lines without a trailing number are headings" do
      assert Tables.extract_rows("PART ONE\n目录") == [["heading", "PART ONE"], ["heading", "目录"]]
    end

    test "blank lines and surrounding whitespace are ignored" do
      assert Tables.extract_rows("\n\n   Heading   \n\n") == [["heading", "Heading"]]
      assert Tables.extract_rows("") == []
    end

    test "page number capture is at most 4 digits" do
      assert [["entry", _, page]] = Tables.extract_rows("Population 12345")
      assert String.length(page) <= 4
    end
  end

  describe "score/2" do
    defp gt(rows, header \\ nil) do
      t = %{"rows" => rows}
      t = if header, do: Map.put(t, "header", header), else: t
      %{"tables" => [t]}
    end

    test "perfect match" do
      text = "| a | b | c |\n|---|---|---|\n| d | e | f |"
      s = Tables.score(text, gt([["a", "b", "c"], ["d", "e", "f"]]))
      assert s == %{row_f1: 1.0, page_acc: nil, gt_rows: 2, hyp_rows: 2}
    end

    test "header rows count as GT rows" do
      text = "| H1 | H2 | H3 |\n|---|---|---|\n| a | b | c |"
      s = Tables.score(text, gt([["a", "b", "c"]], ["H1", "H2", "H3"]))
      assert %{row_f1: 1.0, gt_rows: 2, hyp_rows: 2} = s

      s = Tables.score("| a | b | c |", gt([["a", "b", "c"]], ["H1", "H2", "H3"]))
      assert s.gt_rows == 2
      assert s.row_f1 == Float.round(2 * 1.0 * 0.5 / 1.5, 4)
    end

    test "rows spread over several tables are pooled" do
      g = %{"tables" => [%{"rows" => [["a", "b"]]}, %{"rows" => [["c", "d"]]}]}
      assert %{row_f1: 1.0, gt_rows: 2} = Tables.score("a | b |\nc | d |", g)
    end

    test "missing rows lower recall; extra rows lower precision" do
      g = gt([["alpha", "1"], ["beta", "2"], ["gamma", "3"], ["delta", "4"]])
      half = Tables.score("| alpha | x1 | y |\n| beta | x2 | y |", g)
      assert half.row_f1 < 1.0 and half.row_f1 > 0.0
    end

    test "nothing recognized" do
      assert %{row_f1: +0.0, hyp_rows: 0} = Tables.score("", gt([["a", "b"]]))
      assert %{row_f1: +0.0, hyp_rows: 0} = Tables.score(nil, gt([["a", "b"]]))
    end

    test "rows are matched one-to-one" do
      # two identical output rows can only match one GT row
      s = Tables.score("| a | b | c |\n| a | b | c |", gt([["a", "b", "c"]]))
      assert s.row_f1 == Float.round(2 * 0.5 * 1.0 / 1.5, 4)
    end

    test "dissimilar rows (sim <= 0.3) don't match" do
      assert Tables.score("zzzzzzzzzz", gt([["abc", "def"]])).row_f1 == 0.0
    end

    test "TOC page accuracy" do
      g = gt([["entry", "序言", "49"], ["entry", "结论", "51"], ["heading", "目录"]])
      s = Tables.score("目录\n序言 ...... 49\n结论 ..... 50", g)
      assert s.page_acc == 0.5
      assert s.gt_rows == 3
      assert s.row_f1 > 0.9
    end

    test "TOC page accuracy counts unmatched entries as wrong" do
      g = gt([["entry", "Introduction", "1"], ["entry", "Conclusion", "99"]])
      assert Tables.score("Introduction ..... 1", g).page_acc == 0.5
    end

    test "two-column numeric data tables are not mistaken for TOC entries" do
      # `| 1990 | 45 |` is parsed as ["entry", "1990", "45"], which then fails
      # to match the GT row ["1990", "45"] (similarity < 0.3)
      g = gt([["1990", "45"], ["1991", "47"]])
      assert Tables.score("| 1990 | 45 |\n| 1991 | 47 |", g).row_f1 == 1.0
    end

    test "HTML table input is converted before scoring" do
      html =
        "<table><tr><th>H1</th><th>H2</th><th>H3</th></tr>" <>
          "<tr><td>a</td><td>b</td><td>c</td></tr></table>"

      s = Tables.score(html, gt([["a", "b", "c"]], ["H1", "H2", "H3"]))
      assert %{row_f1: 1.0, gt_rows: 2, hyp_rows: 2} = s
    end
  end
end
