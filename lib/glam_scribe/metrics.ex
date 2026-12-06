defmodule GlamScribe.Metrics do
  @moduledoc """
  Text accuracy metrics for evals.

    * `cer`  – character error rate (Levenshtein / reference length) on
               normalized text. Order-sensitive, so reading-order mistakes
               show up here.
    * `wer`  – word error rate, order-sensitive.
    * `bow_f1` – bag-of-words F1, order-*insensitive*. A high bow_f1 with a
               high cer points at reading-order problems rather than
               recognition problems.
  """

  def normalize(text) do
    text
    |> String.normalize(:nfc)
    # strip markdown/HTML formatting that models add but transcribers don't
    |> String.replace(~r/<[^>]+>/u, " ")
    # thousands separators: "88 247.2" (thin/normal space) == "88247.2"
    |> String.replace(~r/(?<=\d)[ \x{2009}\x{202F}\x{00A0}](?=\d{3}(?!\d))/u, "")
    |> String.replace(~r/^\s{0,3}#+\s*/mu, "")
    |> String.replace(~r/\*\*|__|`|~~/u, "")
    |> String.replace(~r/^\s*[-*]\s+/mu, "")
    |> String.replace(~r/\[\?\]/u, "")
    |> String.replace(~r/[⟦⟧]/u, "")
    # dot leaders (TOCs) are typography, not text
    |> String.replace(~r/[.\x{2026}\x{00B7}\x{22EF}\x{30FB}_]{3,}/u, " ")
    # table cell delimiters (markdown pipes, separator rows) are not text
    |> String.replace(~r/^\s*\|?\s*:?-{3,}.*$/mu, "")
    |> String.replace("|", " ")
    # unify quotes/dashes
    # 〃 (ditto mark) is how CJK tables write the " that models output
    |> String.replace(~r/[“”„«»〃]/u, "\"")
    |> String.replace(~r/[‘’‚]/u, "'")
    |> String.replace(~r/[–—]/u, "-")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  @doc """
  Order-robust scoring. Output blocks (split on blank lines) are placed at
  the position in the reference where they best anchor, then CER is
  computed on the re-ordered text (`cer_ro`: recognition quality only).
  `order_tau` is Kendall's tau between the output's block order and the
  re-ordered order (1.0 = same order as the reference).
  """
  def score_reordered(hyp, ref) do
    ref = ref || ""

    if String.contains?(ref, "⟦") do
      ref
      |> best_reading(&do_score_reordered(hyp, &1).cer_ro)
      |> then(&do_score_reordered(hyp, &1))
    else
      do_score_reordered(hyp, ref)
    end
  end

  defp do_score_reordered(hyp, ref) do
    r = normalize(ref || "")
    cjk = cjk?(r)
    prep = fn t -> if cjk, do: String.replace(t, ~r/\s+/u, ""), else: t end
    rp = prep.(r)

    blocks =
      (hyp || "")
      |> String.split(~r/\n\s*\n/u, trim: true)
      |> Enum.map(&prep.(normalize(&1)))
      |> Enum.reject(&(&1 == ""))

    {placed, _} =
      blocks
      |> Enum.with_index()
      |> Enum.map_reduce(0, fn {b, i}, last ->
        pos = anchor(b, rp) || last
        {{pos, i, b}, pos}
      end)

    sorted = Enum.sort_by(placed, fn {pos, i, _} -> {pos, i} end)
    joined = sorted |> Enum.map(&elem(&1, 2)) |> Enum.join(if(cjk, do: "", else: " "))
    cer_ro = score(joined, ref).cer

    %{cer_ro: cer_ro, order_tau: kendall(Enum.map(sorted, &elem(&1, 1)))}
  end

  # where in the reference does this block start? try exact substring of
  # its first/last chars at decreasing lengths
  defp anchor(block, ref) do
    len = String.length(block)

    [40, 20, 10]
    |> Enum.filter(&(&1 <= len))
    |> Enum.find_value(fn n ->
      head = String.slice(block, 0, n)
      tail = String.slice(block, -n, n)

      case :binary.match(ref, head) do
        {p, _} ->
          p

        :nomatch ->
          case :binary.match(ref, tail) do
            {p, _} -> max(p - byte_size(block) + byte_size(tail), 0)
            :nomatch -> nil
          end
      end
    end)
  end

  defp kendall(order) when length(order) < 2, do: 1.0

  defp kendall(order) do
    pairs =
      for {a, i} <- Enum.with_index(order), {b, j} <- Enum.with_index(order), i < j, do: a < b

    n = length(pairs)
    concordant = Enum.count(pairs, & &1)
    Float.round((2 * concordant - n) / n, 3)
  end

  @doc """
  Score `hyp` against `ref`. Ground truth may mark OPTIONAL text with ⟦…⟧
  (e.g. legible text that was cancelled/struck through): each optional span
  counts or not, whichever scores better (`best_reading/2`) — so including
  or omitting it is never penalized, span by span.
  """
  def score(hyp, ref) do
    ref = ref || ""

    if String.contains?(ref, "⟦") do
      ref |> best_reading(&do_score(hyp, &1).cer) |> then(&do_score(hyp, &1))
    else
      do_score(hyp, ref)
    end
  end

  @max_compare 12_000
  @hyp_factor 2
  @hyp_slack 200
  @outlier_factor 10
  @outlier_slack 1_000

  @doc """
  CER of untrusted `hyp` against `ref` with the work bounded (Levenshtein
  is O(n·m), and volunteer text may be 200k characters):

    * `ref` is cut to #{@max_compare} characters;
    * a `hyp` longer than #{@outlier_factor}× `ref` + #{@outlier_slack} isn't compared at
      all: CER 1.0 (`:too_long`);
    * otherwise `hyp` is cut to #{@hyp_factor}× `ref` + #{@hyp_slack} (`:truncated`), which
      still scores ≥ ~1 for anything that long, so the verdict is the same.

  Returns `%{cer: float, outcome: :scored | :truncated | :too_long,
  compared: characters of hyp compared}`.
  """
  def bounded_cer(hyp, ref) do
    ref = String.slice(ref || "", 0, @max_compare)
    hyp = hyp || ""
    ref_len = String.length(ref)
    hyp_len = String.length(hyp)
    cap = @hyp_factor * ref_len + @hyp_slack

    cond do
      hyp_len > @outlier_factor * ref_len + @outlier_slack ->
        %{cer: 1.0, outcome: :too_long, compared: 0}

      hyp_len > cap ->
        %{cer: score(String.slice(hyp, 0, cap), ref).cer, outcome: :truncated, compared: cap}

      true ->
        %{cer: score(hyp, ref).cer, outcome: :scored, compared: hyp_len}
    end
  end

  @doc """
  The reading of `ref` that `score/2` scores `hyp` against: with or without
  its ⟦optional⟧ spans, whichever is closer (markers removed). For showing a
  word diff that agrees with the score.
  """
  def closest_reading(hyp, ref) when is_binary(ref) do
    if String.contains?(ref, "⟦") do
      best_reading(ref, &do_score(hyp, &1).cer)
    else
      ref
    end
  end

  def closest_reading(_hyp, ref), do: ref

  @doc """
  The two readings of a reference with ⟦optional⟧ spans: kept and removed.

      iex> GlamScribe.Metrics.optional_variants("a ⟦b⟧ c")
      ["a b c", "a c"]
  """
  def optional_variants(ref), do: [reading(ref, :all), reading(ref, MapSet.new())]

  @doc """
  The reading of `ref` (⟦optional⟧ spans each kept or dropped) with the
  lowest `cost`: all spans kept, then each dropped in turn when that lowers
  the cost (one pass, so a page with n spans costs n + 2 scorings, not
  2ⁿ), or all dropped if that's lower still. A reading that keeps some
  struck words and not others isn't held to all-or-nothing. (Greedy, so
  two spans whose words resemble each other can be mis-chosen; struck
  words rarely do.)

      iex> cost = &GlamScribe.Metrics.score("took quarters was billeted at C.V.D.", &1).cer
      iex> GlamScribe.Metrics.best_reading("took quarters ⟦was billeted⟧ at ⟦Carl Van Doren⟧ C.V.D.", cost)
      "took quarters was billeted at C.V.D."
  """
  def best_reading(ref, cost) do
    spans = ref |> spans() |> Enum.filter(&match?({:opt, _, _}, &1)) |> Enum.map(&elem(&1, 1))
    all = MapSet.new(spans)

    {kept, kept_cost} =
      Enum.reduce(spans, {all, cost.(reading(ref, all))}, fn i, {keep, c} ->
        without = MapSet.delete(keep, i)
        c2 = cost.(reading(ref, without))
        if c2 < c, do: {without, c2}, else: {keep, c}
      end)

    none = reading(ref, MapSet.new())
    if cost.(none) < kept_cost, do: none, else: reading(ref, kept)
  end

  # the reference as text and numbered optional spans
  defp spans(ref) do
    ~r/⟦(.*?)⟧/su
    |> Regex.split(ref, include_captures: true)
    |> Enum.map_reduce(0, fn
      "⟦" <> _ = span, i ->
        {{:opt, i, span |> String.trim_leading("⟦") |> String.trim_trailing("⟧")}, i + 1}

      text, i ->
        {{:text, text}, i}
    end)
    |> elem(0)
  end

  defp reading(ref, keep) do
    ref
    |> spans()
    |> Enum.map_join(fn
      {:text, t} -> t
      {:opt, i, t} -> if keep == :all or MapSet.member?(keep, i), do: t, else: ""
    end)
    |> then(&if(keep == :all, do: &1, else: String.replace(&1, ~r/[ \t]{2,}/u, " ")))
  end

  defp do_score(hyp, ref) do
    h = normalize(hyp || "")
    r = normalize(ref || "")

    # CJK text has no word spaces and line breaks fall anywhere: compare
    # characters with whitespace removed, and use characters as "words".
    {h, r, tokenize} =
      if cjk?(r) do
        strip = &String.replace(&1, ~r/\s+/u, "")
        {strip.(h), strip.(r), &String.graphemes/1}
      else
        {h, r, &String.split(&1, " ", trim: true)}
      end

    hc = String.graphemes(h)
    rc = String.graphemes(r)
    hw = tokenize.(h)
    rw = tokenize.(r)

    %{
      # empty reference (image-only page): any output is a hallucination
      cer:
        if(rc == [],
          do: if(hc == [], do: 0.0, else: 1.0),
          else: rate(levenshtein(hc, rc), length(rc))
        ),
      wer: rate(levenshtein(hw, rw), length(rw)),
      bow_f1: bow_f1(hw, rw),
      ref_chars: length(rc),
      hyp_chars: length(hc)
    }
  end

  def cjk?(text) do
    hist = GlamScribe.Quality.script_histogram(text)
    total = hist |> Map.values() |> Enum.sum()
    cjk = Map.get(hist, :han, 0) + Map.get(hist, :kana, 0) + Map.get(hist, :hangul, 0)
    total > 0 and cjk / total > 0.5
  end

  defp rate(_d, 0), do: 0.0
  defp rate(d, n), do: Float.round(d / n, 4)

  def bow_f1(hw, rw) do
    strip = fn ws ->
      Enum.map(ws, &String.replace(&1, ~r/[[:punct:]]/u, "")) |> Enum.reject(&(&1 == ""))
    end

    h = strip.(hw) |> Enum.frequencies()
    r = strip.(rw) |> Enum.frequencies()
    overlap = Enum.reduce(h, 0, fn {w, c}, acc -> acc + min(c, Map.get(r, w, 0)) end)
    hn = h |> Map.values() |> Enum.sum()
    rn = r |> Map.values() |> Enum.sum()

    cond do
      hn == 0 or rn == 0 ->
        0.0

      overlap == 0 ->
        0.0

      true ->
        p = overlap / hn
        rc = overlap / rn
        Float.round(2 * p * rc / (p + rc), 4)
    end
  end

  @doc "Levenshtein distance over two lists (two-row DP)."
  def levenshtein(a, b) when length(a) < length(b), do: levenshtein(b, a)
  def levenshtein(a, []), do: length(a)

  def levenshtein(a, b) do
    bt = List.to_tuple(b)
    n = tuple_size(bt)
    first = Enum.to_list(0..n)

    a
    |> Enum.with_index(1)
    |> Enum.reduce(first, fn {ca, i}, prev ->
      row_step(prev, ca, bt, 0, n, [i], i)
    end)
    |> List.last()
  end

  # prev is the previous row as a list starting at column j; we walk it.
  defp row_step([_diag], _ca, _bt, _j, _n, acc, _left), do: Enum.reverse(acc)

  defp row_step([diag, up | rest], ca, bt, j, n, acc, left) do
    cost = if elem(bt, j) == ca, do: 0, else: 1
    v = min(min(up + 1, left + 1), diag + cost)
    row_step([up | rest], ca, bt, j + 1, n, [v | acc], v)
  end
end
