defmodule GlamScribe.TextDiffTest do
  use ExUnit.Case, async: true

  alias GlamScribe.TextDiff

  doctest TextDiff

  test "edge cases" do
    assert TextDiff.myers([], []) == []
    assert TextDiff.myers([], [1, 2]) == [ins: [1, 2]]
    assert TextDiff.myers([1, 2], []) == [del: [1, 2]]
  end

  test "edit script reconstructs both sides with a minimal number of edits" do
    for _ <- 1..300 do
      a = for _ <- 1..:rand.uniform(15), do: :rand.uniform(4)
      b = for _ <- 1..:rand.uniform(15), do: :rand.uniform(4)
      s = TextDiff.myers(a, b)
      assert Enum.flat_map(s, fn {op, xs} -> if op in [:eq, :del], do: xs, else: [] end) == a
      assert Enum.flat_map(s, fn {op, xs} -> if op in [:eq, :ins], do: xs, else: [] end) == b
      assert Enum.sum(for {:eq, xs} <- s, do: length(xs)) == lcs(a, b)
    end
  end

  test "ignores markdown and quote variants, keeps paragraph breaks" do
    runs = TextDiff.diff_tokens("“Hello” world\n\nnext", "**\"Hello\"** world\n\nnext")
    assert [{:eq, toks}] = runs
    assert Enum.map(toks, & &1.break) == [false, true, true]
  end

  defp lcs(a, b) do
    Enum.reduce(a, List.duplicate(0, length(b) + 1), fn x, prev ->
      b
      |> Enum.zip(Enum.zip(prev, tl(prev)))
      |> Enum.reduce([0], fn {y, {diag, up}}, [left | _] = row ->
        [if(x == y, do: diag + 1, else: max(up, left)) | row]
      end)
      |> Enum.reverse()
    end)
    |> List.last()
  end

  test "CJK text is diffed per character" do
    toks = GlamScribe.TextDiff.tokenize("一、阶级成份档案 (49)") |> Enum.map(& &1.text)
    assert toks == ["一", "、", "阶", "级", "成", "份", "档", "案", "(49)"]
  end

  test "no text has no tokens" do
    assert GlamScribe.TextDiff.tokenize(nil) == []
  end

  test "Latin words stay whole" do
    assert GlamScribe.TextDiff.tokenize("Hello world") |> Enum.map(& &1.text) == [
             "Hello",
             "world"
           ]
  end
end
