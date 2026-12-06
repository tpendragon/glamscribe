defmodule GlamScribe.Search do
  @moduledoc """
  Search inside one item's OCR, for IIIF Content Search
  (`GlamScribeWeb.IIIFSearchController`). Postgres and Elixir only.

  **Index.** `search_segments` holds each finished page's annotation texts
  (`GlamScribe.IIIF.Annotations.segments/1`: a hit's id and box are its
  annotation's), as written and folded (`GlamScribe.Search.Fold`). Page
  furniture (page numbers) is left out. `ensure_indexed/1` brings an item up
  to date before it's searched: pages read or re-read since (their
  `updated_at` differs) or indexed by an older format (`rev/0`) are indexed
  again, and pages no longer finished lose their segments. Each costs two
  short queries when nothing changed; the first search of a long book folds
  its text (about 2 MB a second).

  **Matching** (`GlamScribe.Search.Query`): every term must occur somewhere in
  the item; the hits are each occurrence of each term, in reading order
  (canvas, then annotation, then position), at most #{1000}. One query finds
  the segments holding any term (`strpos` over the item's folded text, no
  full-text index), #{200} at a time in reading order, until there are
  enough hits; Elixir checks word boundaries, and folds again only the
  segments on the page of hits asked for, to show each match in its
  original spelling with the words around it. Each query has 2 seconds;
  past that `search/3` answers `:timeout`.
  """
  import Ecto.Query

  alias GlamScribe.{Dataset, Repo}
  alias GlamScribe.IIIF.Annotations
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Search.{Fold, Segment}

  # the index's format: bump when folding or segments change
  @rev 1
  @max_hits 1000
  @page_size 200
  # graphemes of context on either side of a match
  @context 50
  @furniture ~w(page_number number)

  def rev, do: @rev
  def page_size, do: @page_size
  def max_hits, do: @max_hits

  # ---- index -------------------------------------------------------------------

  @doc """
  Index whatever of `item` has changed since it was last searched. Pages are
  indexed one item at a time (a Postgres advisory lock), all in one
  transaction: a search that arrives meanwhile waits, then finds nothing
  left to do.
  """
  def ensure_indexed(%Item{id: id} = item) do
    Repo.delete_all(
      from s in Segment,
        as: :s,
        where:
          s.item_id == ^id and
            not exists(
              from p in Page,
                where: p.id == parent_as(:s).page_id and p.status == "done",
                select: 1
            )
    )

    if stale_page_ids(id) != [] do
      Repo.transaction(
        fn ->
          Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["search:" <> id])

          id
          |> stale_page_ids()
          |> Enum.chunk_every(100)
          |> Enum.each(&index_pages(item, &1))
        end,
        timeout: 120_000
      )
    end

    :ok
  end

  # done pages without current segments, in reading order
  defp stale_page_ids(id) do
    Repo.all(
      from p in Page,
        as: :p,
        where: p.item_id == ^id and p.status == "done",
        where:
          not exists(
            from s in Segment,
              where:
                s.page_id == parent_as(:p).id and s.page_updated_at == parent_as(:p).updated_at and
                  s.rev == ^@rev,
              select: 1
          ),
        order_by: p.canvas_index,
        select: p.id
    )
  end

  # (inside ensure_indexed's transaction)
  defp index_pages(item, ids) do
    rows =
      from(p in Page, where: p.id in ^ids, order_by: p.canvas_index)
      |> Repo.all()
      |> Enum.flat_map(&rows(item, &1))

    Repo.delete_all(from s in Segment, where: s.page_id in ^ids)

    for chunk <- Enum.chunk_every(rows, 1000) do
      Repo.insert_all(Segment, chunk)
    end
  end

  defp rows(item, page) do
    record = Dataset.record(item, page)
    whole = whole_page(record)

    segments =
      record
      |> Annotations.segments()
      |> Enum.reject(&(&1.label in @furniture))
      # a page with nothing to search still gets a row: it has been indexed
      |> then(&if(&1 == [], do: [%{key: "", text: "", box: nil}], else: &1))

    for {seg, ord} <- Enum.with_index(segments) do
      {x, y, w, h} = seg.box || whole || {nil, nil, nil, nil}

      %{
        item_id: item.id,
        page_id: page.id,
        canvas_index: page.canvas_index,
        canvas_id: page.canvas_id,
        ord: ord,
        anno_key: seg.key,
        x: int(x),
        y: int(y),
        w: int(w),
        h: int(h),
        text: seg.text,
        folded: Fold.fold(seg.text),
        page_updated_at: page.updated_at,
        rev: @rev
      }
    end
  end

  # the whole canvas as a box: viewers zoom to a hit's region
  defp whole_page(%{"width" => w, "height" => h})
       when is_integer(w) and is_integer(h) and w > 0 and h > 0,
       do: {0, 0, w, h}

  defp whole_page(_), do: nil

  defp int(nil), do: nil
  defp int(n), do: round(n)

  # ---- search ------------------------------------------------------------------

  @doc """
  The hits for `terms` (`GlamScribe.Search.Query.parse/1`) in `item`, which
  `ensure_indexed/1` has brought up to date: `%{total: n, hits: [hit]}`, the
  hits of page `page` (0-based, `page_size/0` a page). A hit:
  `%{canvas_index, canvas_id, anno_key, box, offset, before, match, after}`,
  `box` `{x, y, w, h}` or nil, `offset` its folded position (unique within
  its annotation).
  """
  def search(_item, [], _page), do: %{total: 0, hits: []}

  def search(%Item{id: id}, terms, page) do
    {:ok, hits} =
      Repo.transaction(fn ->
        Repo.query!("SELECT set_config('statement_timeout', $1, true)", [statement_timeout()])
        {hits, seen, capped?} = scan(id, terms, @max_hits)
        missing = Enum.reject(terms, &MapSet.member?(seen, &1.text))

        # every term somewhere in the item: a term the whole scan didn't see
        # isn't there; one a capped scan didn't reach is looked for alone
        all? = missing == [] or (capped? and Enum.all?(missing, &found?(id, &1)))
        if all?, do: hits, else: []
      end)

    %{
      total: length(hits),
      hits: hits |> Enum.slice(page * @page_size, @page_size) |> with_context()
    }
  rescue
    e in Postgrex.Error ->
      if e.postgres[:code] == :query_canceled, do: :timeout, else: reraise(e, __STACKTRACE__)
  end

  defp statement_timeout,
    do: to_string(Application.get_env(:glam_scribe, :search_statement_timeout_ms, 2000))

  defp found?(id, term) do
    {hits, _, _} = scan(id, [term], 1)
    hits != []
  end

  @batch 200

  # The hits for `terms`, in reading order, up to `cap`, the item's segments
  # read @batch at a time so memory stays bounded however common a term is:
  # `{hits, terms seen (MapSet of texts), stopped at the cap?}`.
  defp scan(id, terms, cap), do: scan(id, terms, cap, nil, [], 0, MapSet.new())

  defp scan(id, terms, cap, after_key, acc, count, seen) do
    segments = Repo.all(batch_query(id, terms, after_key))

    {acc, count, seen} =
      Enum.reduce_while(segments, {acc, count, seen}, fn seg, {acc, count, seen} ->
        found = for t <- terms, m = matches(seg, t), m != [], do: {t.text, m}
        hits = found |> Enum.flat_map(&elem(&1, 1)) |> drop_overlaps()
        seen = Enum.reduce(found, seen, &MapSet.put(&2, elem(&1, 0)))
        state = {Enum.reverse(hits, acc), count + length(hits), seen}
        if elem(state, 1) >= cap, do: {:halt, state}, else: {:cont, state}
      end)

    cond do
      count >= cap ->
        {acc |> Enum.reverse() |> Enum.take(cap), seen, true}

      length(segments) < @batch ->
        {Enum.reverse(acc), seen, false}

      true ->
        last = List.last(segments)
        scan(id, terms, cap, {last.canvas_index, last.ord}, acc, count, seen)
    end
  end

  defp batch_query(id, terms, after_key) do
    any_term =
      Enum.reduce(terms, false, fn t, acc ->
        dynamic([s], ^acc or fragment("strpos(?, ?) > 0", s.folded, ^t.text))
      end)

    query =
      from s in Segment,
        where: s.item_id == ^id,
        where: ^any_term,
        order_by: [s.canvas_index, s.ord],
        limit: @batch,
        select: map(s, [:id, :canvas_index, :canvas_id, :ord, :anno_key, :x, :y, :w, :h, :folded])

    case after_key do
      nil ->
        query

      {c, o} ->
        where(query, [s], s.canvas_index > ^c or (s.canvas_index == ^c and s.ord > ^o))
    end
  end

  @doc """
  Where `terms` match in `text`, as `search/3` would match them: `{start,
  length}` byte ranges of `text`, in order, not overlapping (for marking
  matches in a page's text).

      iex> GlamScribe.Search.ranges("Въ Москвѣ", GlamScribe.Search.Query.parse("москве"))
      [{5, 12}]
  """
  def ranges(text, terms) do
    {folded, map} = Fold.fold_with_map(text)
    seg = %{id: nil, canvas_index: nil, canvas_id: nil, ord: nil, anno_key: nil, folded: folded}

    terms
    |> Enum.flat_map(&matches(seg, &1))
    |> drop_overlaps()
    |> Enum.map(&Fold.original_range(map, &1.offset, &1.length))
  end

  # the matches of term `t` in a segment's folded text
  defp matches(seg, t) do
    folded = seg.folded

    for {pos, len} <- :binary.matches(folded, t.text),
        starts_word?(folded, pos, t.text),
        not t.exact? or ends_word?(folded, pos + len, t.text) do
      seg
      |> Map.take([:id, :canvas_index, :canvas_id, :ord, :anno_key])
      |> Map.merge(%{box: box(seg), offset: pos, length: len})
    end
  end

  defp box(%{x: x, y: y, w: w, h: h}) when is_integer(x) and is_integer(w) and w > 0 and h > 0,
    do: {x, y, w, h}

  defp box(_), do: nil

  defp starts_word?(_folded, 0, _term), do: true

  defp starts_word?(folded, pos, term) do
    prev = prev_char(folded, pos)

    Fold.spaceless?(term) or Fold.prefixing?(term) or not Fold.word_char?(prev) or
      Fold.spaceless?(prev)
  end

  defp ends_word?(folded, pos, term) do
    case String.next_codepoint(binary_part(folded, pos, byte_size(folded) - pos)) do
      nil ->
        true

      {next, _} ->
        not Fold.word_char?(next) or Fold.spaceless?(next) or Fold.spaceless?(String.last(term))
    end
  end

  # the codepoint ending at byte `pos` of valid UTF-8
  # (a match starts on a character boundary: UTF-8 is self-synchronizing)
  defp prev_char(bin, pos) do
    Enum.find_value(1..min(4, pos), fn k ->
      c = binary_part(bin, pos - k, k)
      if String.valid?(c) and String.length(c) == 1, do: c
    end)
  end

  # one hit per place (in one segment): a longer term's match covering a
  # shorter one's wins
  defp drop_overlaps(hits) do
    hits
    |> Enum.sort_by(&{&1.offset, -&1.length})
    |> Enum.reduce({[], -1}, fn h, {kept, reach} ->
      if h.offset < reach, do: {kept, reach}, else: {[h | kept], h.offset + h.length}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  # the matches in their original spelling, with the words around them
  defp with_context([]), do: []

  # (one segment's offset map at a time; only a window of text around each
  # match is cut into graphemes)
  defp with_context(hits) do
    ids = hits |> Enum.map(& &1.id) |> Enum.uniq()
    texts = Map.new(Repo.all(from s in Segment, where: s.id in ^ids, select: {s.id, s.text}))

    hits
    |> Enum.chunk_by(& &1.id)
    |> Enum.flat_map(fn [%{id: id} | _] = same_segment ->
      text = texts[id]
      {_, map} = Fold.fold_with_map(text)

      for h <- same_segment do
        {start, len} = Fold.original_range(map, h.offset, h.length)
        rest = start + len

        h
        |> Map.drop([:id, :length])
        |> Map.merge(%{
          before: text |> window_before(start) |> tail_words(),
          match: text |> binary_part(start, len) |> squash(),
          after: text |> window_after(rest) |> head_words()
        })
      end
    end)
  end

  # enough bytes for @context graphemes of nearly any script
  @window @context * 16

  defp window_before(text, pos) do
    from = max(pos - @window, 0)
    text |> binary_part(from, pos - from) |> drop_continuation()
  end

  defp window_after(text, pos) do
    len = min(byte_size(text) - pos, @window)
    text |> binary_part(pos, len) |> trim_invalid_tail()
  end

  # a window cut inside a character: its stray bytes go
  defp drop_continuation(<<0b10::2, _::6, rest::binary>>), do: drop_continuation(rest)
  defp drop_continuation(s), do: s

  defp trim_invalid_tail(s) do
    case String.chunk(s, :valid) do
      [valid | _] -> if String.valid?(valid), do: valid, else: ""
      [] -> ""
    end
  end

  defp tail_words(s) do
    g = String.graphemes(s)

    if length(g) <= @context,
      do: squash_keep_edges(s),
      else:
        g
        |> Enum.take(-@context)
        |> Enum.join()
        |> drop_partial_word(:leading)
        |> squash_keep_edges()
  end

  defp head_words(s) do
    g = String.graphemes(s)

    if length(g) <= @context,
      do: squash_keep_edges(s),
      else:
        g
        |> Enum.take(@context)
        |> Enum.join()
        |> drop_partial_word(:trailing)
        |> squash_keep_edges()
  end

  # a cut word at the edge is dropped, unless it's all there is (no spaces)
  defp drop_partial_word(s, :leading) do
    case String.split(s, ~r/\s/u, parts: 2) do
      [_, rest] -> rest
      _ -> s
    end
  end

  defp drop_partial_word(s, :trailing) do
    case Regex.run(~r/^(.*)\s\S*$/us, s) do
      [_, kept] -> kept
      _ -> s
    end
  end

  defp squash(s), do: s |> String.replace(~r/\s+/u, " ") |> String.trim()
  # whitespace collapsed; one space kept at the edges, so prefix + match + suffix reads
  defp squash_keep_edges(s), do: String.replace(s, ~r/\s+/u, " ")
end
