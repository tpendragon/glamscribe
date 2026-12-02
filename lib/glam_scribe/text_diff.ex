defmodule GlamScribe.TextDiff do
  @moduledoc """
  Word-level diff between a reference (ground truth) and a hypothesis (OCR
  output), for display.

  Words are compared on a normalized key (`GlamScribe.Metrics.normalize/1`
  applied per word, so markdown markup and quote/dash variants don't count as
  differences) using a Myers shortest-edit-script diff. The original
  spellings are kept for rendering, along with whether each word was followed
  by a paragraph break.

      iex> GlamScribe.TextDiff.diff("the cat sat", "the bat sat")
      [{:eq, ["the"]}, {:del, ["cat"]}, {:ins, ["bat"]}, {:eq, ["sat"]}]
  """

  alias GlamScribe.Metrics

  @type op :: :eq | :del | :ins
  @type token :: %{text: String.t(), key: String.t(), break: boolean()}

  @doc "Returns `[{op, [word]}]` runs. `:del` = only in ref, `:ins` = only in hyp."
  def diff(ref, hyp) do
    ref
    |> diff_tokens(hyp)
    |> Enum.map(fn {op, toks} -> {op, Enum.map(toks, & &1.text)} end)
  end

  @doc "Like `diff/2` but returns token maps (with `:break` flags) for rendering."
  def diff_tokens(ref, hyp) do
    rt = tokenize(ref)
    ht = tokenize(hyp)
    script = myers(Enum.map(rt, & &1.key), Enum.map(ht, & &1.key))
    rebuild(script, rt, ht, [])
  end

  @doc "Summary counts of a diff: words equal / deleted / inserted."
  def stats(runs) do
    Enum.reduce(runs, %{eq: 0, del: 0, ins: 0}, fn {op, ws}, acc ->
      Map.update!(acc, op, &(&1 + length(ws)))
    end)
  end

  @token_re ~r/[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]|[^\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]+/u

  @doc false
  def tokenize(nil), do: []

  def tokenize(text) do
    # split into paragraphs on blank lines, then words on whitespace
    text
    |> String.split(~r/\n\s*\n/u, trim: true)
    |> Enum.flat_map(fn para ->
      # CJK has no word spaces: each Han/kana/Hangul character is its own
      # token; runs of other characters (Latin words, digits) stay whole.
      words =
        para
        |> String.split(~r/\s+/u, trim: true)
        |> Enum.flat_map(&Regex.scan(@token_re, &1))
        |> List.flatten()

      last = length(words) - 1

      words
      |> Enum.with_index()
      |> Enum.map(fn {w, i} -> %{text: w, key: Metrics.normalize(w), break: i == last} end)
    end)
    |> Enum.reject(&(&1.key == ""))
  end

  # Walk the edit script, consuming original tokens from each side so the
  # displayed text keeps original spelling and paragraph breaks.
  defp rebuild([], _rt, _ht, acc), do: Enum.reverse(acc)

  defp rebuild([{:eq, ks} | rest], rt, ht, acc) do
    n = length(ks)
    {_r, rt} = Enum.split(rt, n)
    {h, ht} = Enum.split(ht, n)
    rebuild(rest, rt, ht, [{:eq, h} | acc])
  end

  defp rebuild([{:del, ks} | rest], rt, ht, acc) do
    {r, rt} = Enum.split(rt, length(ks))
    rebuild(rest, rt, ht, [{:del, r} | acc])
  end

  defp rebuild([{:ins, ks} | rest], rt, ht, acc) do
    {h, ht} = Enum.split(ht, length(ks))
    rebuild(rest, rt, ht, [{:ins, h} | acc])
  end

  @doc """
  Myers O(ND) diff of two lists. Returns runs of `{:eq | :del | :ins, list}`
  where `:del` elements come from `a` and `:ins` elements from `b`.
  """
  def myers(a, b) do
    at = List.to_tuple(a)
    bt = List.to_tuple(b)
    n = tuple_size(at)
    m = tuple_size(bt)
    trace = forward(at, bt, n, m)
    edits = backtrack(trace, at, bt, n, m)
    compact(edits)
  end

  # Forward pass: for each d, the furthest-reaching x on each diagonal k.
  # Keeps the V map from each round so we can backtrack.
  defp forward(at, bt, n, m) do
    max = n + m
    do_forward(0, %{1 => 0}, [], at, bt, n, m, max)
  end

  defp do_forward(d, v, trace, at, bt, n, m, max) when d <= max do
    trace = [v | trace]

    result =
      Enum.reduce_while(-d..d//2, v, fn k, v ->
        x =
          if k == -d or (k != d and Map.get(v, k - 1, -1) < Map.get(v, k + 1, -1)),
            do: Map.get(v, k + 1, 0),
            else: Map.get(v, k - 1, 0) + 1

        x = snake(at, bt, x, x - k, n, m)
        v = Map.put(v, k, x)
        if x >= n and x - k >= m, do: {:halt, {:done, v}}, else: {:cont, v}
      end)

    case result do
      {:done, _v} -> trace
      v -> do_forward(d + 1, v, trace, at, bt, n, m, max)
    end
  end

  defp snake(at, bt, x, y, n, m) when x < n and y < m do
    if elem(at, x) == elem(bt, y), do: snake(at, bt, x + 1, y + 1, n, m), else: x
  end

  defp snake(_at, _bt, x, _y, _n, _m), do: x

  # trace is [V_d, V_{d-1}, ..., V_0] where V_d is the state *before* round d.
  defp backtrack(trace, at, bt, n, m) do
    d = length(trace) - 1
    do_backtrack(trace, d, n, m, at, bt, [])
  end

  defp do_backtrack([], _d, _x, _y, _at, _bt, acc), do: acc

  defp do_backtrack([v | rest], d, x, y, at, bt, acc) do
    k = x - y

    prev_k =
      if k == -d or (k != d and Map.get(v, k - 1, -1) < Map.get(v, k + 1, -1)),
        do: k + 1,
        else: k - 1

    prev_x = Map.get(v, prev_k, 0)
    prev_y = prev_x - prev_k
    {x, _y, acc} = walk(x, y, prev_x, prev_y, at, acc)

    acc =
      cond do
        d == 0 -> acc
        x == prev_x -> [{:ins, elem(bt, prev_y)} | acc]
        true -> [{:del, elem(at, prev_x)} | acc]
      end

    do_backtrack(rest, d - 1, prev_x, prev_y, at, bt, acc)
  end

  # Walk back along the snake (equal elements) to the end of the edit.
  defp walk(x, y, px, py, at, acc) when x > px and y > py,
    do: walk(x - 1, y - 1, px, py, at, [{:eq, elem(at, x - 1)} | acc])

  defp walk(x, y, _px, _py, _at, acc), do: {x, y, acc}

  defp compact(edits) do
    edits
    |> Enum.chunk_by(&elem(&1, 0))
    |> Enum.map(fn [{op, _} | _] = run -> {op, Enum.map(run, &elem(&1, 1))} end)
  end
end
