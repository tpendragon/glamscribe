# A large fake library for exercising the public browse pages and their
# queries: by default 5,000 items and ~50,000 pages, one of them with 1,500
# pages. Item ids are prefixed "fake-" and removed on each run.
#
#     DATABASE_NAME=glam_scribe_dev_p5 mix run priv/repo/seeds/large_library.exs
#     ITEMS=5000 PAGES=50000 BENCH=1 DATABASE_NAME=... mix run priv/repo/seeds/large_library.exs
#
# BENCH=1 (or BENCH_ONLY=1, to skip seeding) prints timings and EXPLAIN plans
# for the index page and the 1,500-page item.

Logger.configure(level: :warning)
import Ecto.Query
alias GlamScribe.Repo
alias GlamScribe.Library.{Browse, Item, Page}

env_int = fn name, default ->
  case System.get_env(name) do
    nil -> default
    v -> String.to_integer(v)
  end
end

n_items = env_int.("ITEMS", 5000)
n_pages = env_int.("PAGES", 50_000)
big_item = "fake-big-1500"
big_pages = 1500

seed? = System.get_env("BENCH_ONLY") != "1"

if seed? do
  :rand.seed(:exsss, {1, 2, 3})

  words =
    ~w(history account voyage letters sermons treatise poems annals chronicle travels
       memoirs grammar dictionary catalogue journal discourse essays observations
       description natural geography commentary gospel liturgy almanac atlas songs
       arabic persian ottoman greek roman japanese chinese russian latin hebrew
       princeton empire kingdom island river ancient modern eastern western church)

  languages =
    ["English", "English", "English", "French", "German", "Arabic", "Russian", "Japanese",
     "Greek, Modern (1453-)", "Latin", "Chinese", "Hebrew", "Persian", "Ottoman Turkish",
     "English; French", "Arabic; Persian", "Latin; Greek, Ancient (to 1453)"]

  title = fn i ->
    n = 2 + rem(i, 5)
    ws = for _ <- 1..n, do: Enum.random(words)
    t = ws |> Enum.join(" ") |> String.capitalize()

    case rem(i, 7) do
      0 -> "The " <> t
      1 -> "[" <> t <> "]"
      _ -> t
    end
  end

  {deleted, _} = Repo.delete_all(from i in Item, where: like(i.id, "fake-%"))
  IO.puts("removed #{deleted} earlier fake items")

  # pages per item: the big one gets 1,500, the rest share what's left
  rest = max(n_pages - big_pages, n_items - 1)
  per = rest / max(n_items - 1, 1)
  now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

  plans =
    for i <- 1..n_items do
      id = if i == 1, do: big_item, else: "fake-#{String.pad_leading(Integer.to_string(i), 6, "0")}"
      pages = if i == 1, do: big_pages, else: max(1, round(per * (0.3 + :rand.uniform() * 1.4)))
      # roughly: 30% transcribed, 20% in progress, 50% waiting
      done =
        case :rand.uniform(10) do
          r when r <= 3 -> pages
          r when r <= 5 -> :rand.uniform(pages)
          _ -> 0
        end

      done = if i == 1, do: 400, else: done
      {id, pages, done, now |> NaiveDateTime.add(-i * 37, :second)}
    end

  {t_items, _} =
    :timer.tc(fn ->
      plans
      |> Enum.with_index()
      |> Enum.map(fn {{id, pages, _done, at}, i} ->
        %{
          id: id,
          label: if(id == big_item, do: "A very long register (1,500 pages)", else: title.(i)),
          manifest_url: "https://figgy.example.org/concern/scanned_resources/#{id}/manifest",
          metadata: %{
            "Language" => Enum.random(languages),
            "Creator" => "Author #{rem(i, 300)}",
            "Date" => Integer.to_string(1500 + rem(i * 7, 500))
          },
          status: "processing",
          page_count: pages,
          inserted_at: at,
          updated_at: at
        }
      end)
      |> Enum.chunk_every(1000)
      |> Enum.each(&Repo.insert_all(Item, &1))
    end)

  IO.puts("inserted #{n_items} items in #{div(t_items, 1000)} ms")

  {t_pages, total} =
    :timer.tc(fn ->
      plans
      |> Stream.flat_map(fn {id, pages, done, at} ->
        for c <- 0..(pages - 1) do
          status = if c < done, do: "done", else: Enum.random(~w(pending offered pending))

          %{
            item_id: id,
            canvas_index: c,
            label: "p. #{c + 1}",
            image_service: "https://iiif.example.org/iiif/2/#{id}%2F#{c}",
            width: 2400,
            height: 3200 + rem(c, 3) * 100,
            status: status,
            text: if(status == "done", do: "Fake text of #{id} page #{c + 1}.\n\nLorem ipsum."),
            inserted_at: at,
            updated_at: at
          }
        end
      end)
      |> Stream.chunk_every(2000)
      |> Enum.reduce(0, fn chunk, acc ->
        {n, _} = Repo.insert_all(Page, chunk)
        acc + n
      end)
    end)

  IO.puts("inserted #{total} pages in #{div(t_pages, 1000)} ms")
  Repo.query!("ANALYZE items")
  Repo.query!("ANALYZE pages")
end

if seed? and System.get_env("BENCH") != "1" do
  :ok
else
  time = fn label, fun ->
    # warm once, then the median of 7 runs
    fun.()

    ts =
      for _ <- 1..7 do
        {t, _} = :timer.tc(fun)
        t
      end

    median = ts |> Enum.sort() |> Enum.at(3)
    IO.puts(String.pad_trailing(label, 52) <> :erlang.float_to_binary(median / 1000, decimals: 2) <> " ms")
  end

  # EXPLAIN ANALYZE exactly the SQL a function runs (captured via telemetry)
  explain = fn label, fun ->
    me = self()
    ref = make_ref()

    :telemetry.attach(
      {:explain, ref},
      [:glam_scribe, :repo, :query],
      fn _, _, meta, _ -> send(me, {ref, meta.query, meta.params}) end,
      nil
    )

    fun.()
    :telemetry.detach({:explain, ref})

    Stream.repeatedly(fn ->
      receive do
        {^ref, sql, params} -> {sql, params}
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
    |> Enum.each(fn {sql, params} ->
      %{rows: rows} = Repo.query!("EXPLAIN (ANALYZE, COSTS OFF) " <> sql, params)
      IO.puts("\n-- #{label}\n#{sql}\n" <> Enum.map_join(rows, "\n", &hd/1))
    end)
  end

  f = Browse.parse(%{})
  first = Browse.list(f)
  second = Browse.list(%{f | after: first.next})
  lang = Browse.languages(1) |> List.first() |> elem(0)

  IO.puts("\nIndex page (#{Repo.aggregate(Item, :count)} items, #{Repo.aggregate(Page, :count)} pages)")
  time.("list: first page, recent", fn -> Browse.list(f) end)
  time.("list: page 2 (after cursor)", fn -> Browse.list(%{f | after: first.next}) end)
  time.("list: back (before cursor)", fn -> Browse.list(%{f | before: second.prev}) end)
  time.("list: sort title", fn -> Browse.list(%{f | sort: "title"}) end)
  time.("list: sort progress", fn -> Browse.list(%{f | sort: "progress"}) end)
  time.("list: search \"chronicle\"", fn -> Browse.list(%{f | q: "chronicle"}) end)
  time.("list: search \"voyage arabic\" + done", fn -> Browse.list(%{f | q: "voyage arabic", status: "done"}) end)
  time.("list: lang #{lang} + in_progress", fn -> Browse.list(%{f | lang: lang, status: "in_progress"}) end)
  time.("counts (status tabs), unfiltered", fn -> Browse.counts(f) end)
  time.("counts, search \"chronicle\"", fn -> Browse.counts(%{f | q: "chronicle"}) end)
  time.("languages facet", fn -> Browse.languages() end)

  IO.puts("\nItem #{big_item} (#{big_pages} pages)")
  time.("page_counts (total, done)", fn -> Browse.page_counts(big_item) end)
  time.("thumb window (60 summaries) at page 700", fn -> Browse.page_summaries(big_item, 680, 739) end)
  time.("current page (full row)", fn -> GlamScribe.Library.get_page!(big_item, 700) end)
  time.("full-text window (20 pages)", fn -> Browse.reading_pages(big_item, 690, 709) end)
  time.("[old] list_page_summaries (all 1,500)", fn -> GlamScribe.Library.list_page_summaries(big_item) end)
  time.("[old] reading_pages (all 1,500, text)", fn -> GlamScribe.Library.reading_pages(big_item) end)
  time.("[old] list_items (everything)", fn -> GlamScribe.Library.list_items() end)

  if System.get_env("EXPLAIN") == "1" do
    explain.("list: page 2, recent", fn -> Browse.list(%{f | after: first.next}) end)
    explain.("list: search + done", fn -> Browse.list(%{f | q: "voyage arabic", status: "done"}) end)
    explain.("list: lang + progress sort", fn -> Browse.list(%{f | lang: lang, sort: "progress"}) end)
    explain.("list: title sort", fn -> Browse.list(%{f | sort: "title"}) end)
    explain.("counts, search", fn -> Browse.counts(%{f | q: "chronicle"}) end)
    explain.("languages", fn -> Browse.languages() end)
    explain.("page_counts", fn -> Browse.page_counts(big_item) end)
    explain.("thumb window", fn -> Browse.page_summaries(big_item, 680, 739) end)
  end
end
