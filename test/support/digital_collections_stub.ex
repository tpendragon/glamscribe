defmodule GlamScribe.DigitalCollectionsStub do
  @moduledoc """
  A fake digital-collections.princeton.edu + Figgy for `GlamScribe.HTTPStub`,
  serving the HTML fixtures in `test/support/fixtures/digital_collections/`.

    * `/collections/ethiopic_manuscripts` → `collection.html` (5 items),
      any other collection → 404;
    * `/search` for the fixture collection: pages 1–3 of
      `search_page_N.html` (meant for `per_page: 2`), later pages and other
      facet values → `search_empty.html`;
    * Figgy manifests: `manifest_v2.json` with the requested id, so each
      item gets its own id; ids in `:missing` are 404 for every type.

  Every request is reported to the calling test as
  `{:stub_request, host, path, query_params}`.

  Options: `:missing` (Figgy ids), `:collection` (fixture for the
  collection page), `:search` (`fn page -> {status, body} | nil end`
  overriding search responses).
  """

  import Plug.Conn

  @fixtures Path.expand("fixtures", __DIR__)
  @filter "Ethiopic Manuscripts & Scrolls"
  @ids for n <- 1..4, do: "aaaaaaaa-0000-4000-8000-00000000000#{n}"

  def ids, do: @ids
  def filter, do: @filter

  def fixture(name), do: File.read!(Path.join([@fixtures, "digital_collections", name]))

  def install(opts \\ []) do
    test = self()
    GlamScribe.HTTPStub.stub(&handle(&1, test, opts))
  end

  defp handle(conn, test, opts) do
    conn = fetch_query_params(conn)
    send(test, {:stub_request, conn.host, conn.request_path, conn.query_params})

    case {conn.host, String.split(conn.request_path, "/", trim: true)} do
      {"digital-collections.princeton.edu", ["collections", "ethiopic_manuscripts"]} ->
        html(conn, 200, fixture(Keyword.get(opts, :collection, "collection.html")))

      {"digital-collections.princeton.edu", ["collections", _]} ->
        html(conn, 404, "<h1>Not Found</h1>")

      {"digital-collections.princeton.edu", ["search"]} ->
        search(conn, opts)

      {"figgy.princeton.edu", ["concern", _type, id, "manifest"]} ->
        manifest(conn, id, opts)

      _ ->
        send_resp(conn, 599, "unstubbed #{conn.host}#{conn.request_path}")
    end
  end

  defp search(conn, opts) do
    page = String.to_integer(conn.query_params["page"] || "1")
    override = Keyword.get(opts, :search, fn _ -> nil end).(page)

    cond do
      override ->
        {status, body} = override
        html(conn, status, body)

      conn.query_params["filter"]["collection"] != [@filter] ->
        html(conn, 200, fixture("search_empty.html"))

      page in 1..3 ->
        html(conn, 200, fixture("search_page_#{page}.html"))

      true ->
        html(conn, 200, fixture("search_empty.html"))
    end
  end

  defp manifest(conn, id, opts) do
    if id in Keyword.get(opts, :missing, []) do
      send_resp(conn, 404, "not found")
    else
      m =
        Path.join(@fixtures, "manifest_v2.json")
        |> File.read!()
        |> Jason.decode!()
        |> Map.put("@id", "https://#{conn.host}#{conn.request_path}")
        |> Map.put("label", "Item #{id}")

      Req.Test.json(conn, m)
    end
  end

  defp html(conn, status, body) do
    conn |> put_resp_content_type("text/html") |> send_resp(status, body)
  end
end
