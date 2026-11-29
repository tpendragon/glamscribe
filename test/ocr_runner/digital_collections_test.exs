defmodule OcrRunner.DigitalCollectionsTest do
  use ExUnit.Case, async: false
  use OcrRunner.HTTPStub

  alias OcrRunner.DigitalCollections, as: DC
  alias OcrRunner.DigitalCollectionsStub, as: Stub

  @base "https://digital-collections.princeton.edu"

  setup do
    Stub.install()
    :ok
  end

  describe "parse_input/1" do
    test "collection URLs in their usual forms" do
      for input <- [
            "#{@base}/collections/ethiopic_manuscripts",
            "#{@base}/collections/ethiopic_manuscripts/",
            "#{@base}/collections/ethiopic_manuscripts?q=psalter#top",
            "  HTTPS://digital-collections.princeton.edu/collections/ethiopic_manuscripts\n",
            "http://digital-collections.princeton.edu/collections/ethiopic_manuscripts",
            "digital-collections.princeton.edu/collections/ethiopic_manuscripts",
            "/collections/ethiopic_manuscripts",
            "collections/ethiopic_manuscripts",
            "ethiopic_manuscripts"
          ] do
        assert DC.parse_input(input) == {:slug, "ethiopic_manuscripts"}, input
      end

      assert DC.parse_input("industrial-relations") == {:slug, "industrial-relations"}
    end

    test "a search URL filtered by collection gives the facet value" do
      url = "#{@base}/search?q=&filter%5Bcollection%5D%5B%5D=Ethiopic+Manuscripts&per_page=10"
      assert DC.parse_input(url) == {:filter, "Ethiopic Manuscripts"}
      assert DC.parse_input("#{@base}/search?filter[collection]=X") == {:filter, "X"}
    end

    test "rejects other hosts, blanks and things that aren't collections" do
      assert DC.parse_input("https://example.org/collections/x") == {:error, :unsupported_host}

      assert DC.parse_input("https://dpul.princeton.edu/collections/x") ==
               {:error, :unsupported_host}

      assert DC.parse_input("   ") == {:error, :blank}
      assert DC.parse_input(nil) == {:error, :blank}

      for bad <- [
            "hello world",
            "#{@base}/i/psalter/item/aaaaaaaa-0000-4000-8000-000000000001",
            "#{@base}/search?q=psalter",
            "#{@base}/search",
            "#{@base}/",
            "../etc/passwd",
            "a/b/c"
          ] do
        assert DC.parse_input(bad) == {:error, :invalid_input}, bad
      end
    end
  end

  describe "resolve/1" do
    test "reads title, facet value and item count from the collection page" do
      assert {:ok, c} = DC.resolve("#{@base}/collections/ethiopic_manuscripts")

      assert c == %{
               slug: "ethiopic_manuscripts",
               title: "Ethiopic Manuscripts & Scrolls",
               filter: "Ethiopic Manuscripts & Scrolls",
               source_url: "#{@base}/collections/ethiopic_manuscripts",
               item_count: 5
             }

      # one request, identified with a generic user agent
      assert_received {:stub_request, _, "/collections/ethiopic_manuscripts", _}
      refute_received {:stub_request, _, "/search", _}
    end

    test "falls back to the og:title and a search count" do
      Stub.install(collection: "collection_no_count.html")

      assert {:ok, %{filter: "Ethiopic Manuscripts & Scrolls", item_count: 5}} =
               DC.resolve("ethiopic_manuscripts")

      assert_received {:stub_request, _, "/search", %{"per_page" => "1"}}
    end

    test "a search URL resolves without a collection page" do
      url = DC.search_url(Stub.filter())

      assert {:ok, c} = DC.resolve(url)
      assert c.slug == "ethiopic-manuscripts-scrolls"
      assert c.title == Stub.filter()
      assert c.item_count == 5
      assert c.source_url == url
    end

    test "unknown collections" do
      assert DC.resolve("no-such-collection") == {:error, :not_found}
      assert DC.resolve(DC.search_url("No Such Collection")) == {:error, :not_found}
    end

    test "a collection page without any title is not a collection" do
      OcrRunner.HTTPStub.stub(fn conn -> Req.Test.html(conn, "<html><body></body></html>") end)
      assert DC.resolve("ethiopic_manuscripts") == {:error, :not_found}
    end

    test "invalid input is refused before any request" do
      assert DC.resolve("https://example.org/collections/x") == {:error, :unsupported_host}
      assert DC.resolve("") == {:error, :blank}
      refute_received {:stub_request, _, _, _}
    end

    test "HTTP and transport errors" do
      OcrRunner.HTTPStub.stub(fn conn -> Plug.Conn.send_resp(conn, 503, "busy") end)
      assert DC.resolve("ethiopic_manuscripts") == {:error, {:http, 503}}

      OcrRunner.HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               DC.resolve("ethiopic_manuscripts")
    end

    test "a failing count request" do
      Stub.install(collection: "collection_no_count.html", search: fn _ -> {500, "oops"} end)
      assert DC.resolve("ethiopic_manuscripts") == {:error, {:http, 500}}
      assert DC.resolve(DC.search_url(Stub.filter())) == {:error, {:http, 500}}
    end

    test "a blank og:title falls back to the page heading" do
      OcrRunner.HTTPStub.stub(fn conn ->
        Req.Test.html(conn, """
        <html><head><meta property="og:title" content="  "></head>
        <body><h1>Psalters</h1><span> 3 Items </span></body></html>
        """)
      end)

      assert {:ok, %{title: "Psalters", filter: "Psalters", item_count: 3}} =
               DC.resolve("psalters")
    end
  end

  test "preview/1 gives title, slug and item count" do
    assert DC.preview("ethiopic_manuscripts") ==
             {:ok,
              %{
                title: "Ethiopic Manuscripts & Scrolls",
                slug: "ethiopic_manuscripts",
                item_count: 5,
                source_url: "#{@base}/collections/ethiopic_manuscripts"
              }}

    assert DC.preview("nope") == {:error, :not_found}
  end

  describe "paging" do
    test "fetch_page/3 sends the filter, sort and page size, and dedupes item links" do
      assert {:ok, %{ids: ids, total: 5}} = DC.fetch_page(%{filter: Stub.filter()}, 1, 2)
      assert ids == Enum.take(Stub.ids(), 2)

      assert_received {:stub_request, "digital-collections.princeton.edu", "/search", params}

      assert params == %{
               "q" => "",
               "filter" => %{"collection" => [Stub.filter()]},
               "sort_by" => "recently_added",
               "per_page" => "2",
               "page" => "1"
             }
    end

    test "fetch_page/3 past the end" do
      assert DC.fetch_page(%{filter: Stub.filter()}, 9, 2) == {:ok, %{ids: [], total: 0}}
    end

    test "stream_items/2 pages lazily, skips repeats and stops after a short page" do
      c = %{filter: Stub.filter()}

      assert DC.stream_items(c, per_page: 2) |> Enum.take(1) == [hd(Stub.ids())]
      assert_received {:stub_request, _, "/search", %{"page" => "1"}}
      refute_received {:stub_request, _, "/search", %{"page" => "2"}}

      assert DC.stream_items(c, per_page: 2) |> Enum.to_list() == Stub.ids()
      refute_received {:stub_request, _, "/search", %{"page" => "4"}}
    end

    test "stream_items/2 stops on an empty page and can start later" do
      Stub.install(
        search: fn page -> if page == 3, do: {200, Stub.fixture("search_empty.html")} end
      )

      c = %{filter: Stub.filter()}

      assert DC.stream_items(c, per_page: 2) |> Enum.to_list() == Enum.take(Stub.ids(), 3)

      assert DC.stream_items(c, per_page: 2, start_page: 2) |> Enum.to_list() ==
               Enum.slice(Stub.ids(), 1, 2)
    end

    test "stream_items/1 pages by the configured page size" do
      # the stub's first page is shorter than a real page size, so it stops there
      ids = DC.stream_items(%{filter: Stub.filter()}) |> Enum.to_list()
      assert ids != [] and ids == Enum.take(Stub.ids(), length(ids))
      assert_received {:stub_request, _, "/search", %{"per_page" => per_page}}
      assert per_page == to_string(DC.per_page())
    end

    test "an empty collection streams nothing" do
      assert DC.stream_items(%{filter: "Empty"}, per_page: 2) |> Enum.to_list() == []
    end

    test "stream_items/2 raises on HTTP errors" do
      Stub.install(search: fn page -> if page == 2, do: {502, "bad gateway"} end)

      assert_raise RuntimeError, ~r/page 2.*502/, fn ->
        DC.stream_items(%{filter: Stub.filter()}, per_page: 2) |> Enum.to_list()
      end
    end
  end

  describe "scraping helpers" do
    test "results_count/1 and item_ids/1" do
      assert DC.results_count("<b>View 31,142 Results</b>") == 31_142
      assert DC.results_count("View Results") == 0

      html = ~s(<a href="/item/aaaaaaaa-0000-4000-8000-000000000009">x</a>
                <a href="/i/x/item/not-a-uuid-not-a-uuid-not-a-uuid-xxxxx">y</a>)

      assert DC.item_ids(html) == ["aaaaaaaa-0000-4000-8000-000000000009"]
    end

    test "slugify/1" do
      assert DC.slugify("Princeton’s Holdings of the al-Madani Library") ==
               "princeton-s-holdings-of-the-al-madani-library"

      assert DC.slugify("Ethiopic Manuscripts") == "ethiopic-manuscripts"
      assert DC.slugify("’’") == "collection"
    end

    test "numeric character references in titles" do
      OcrRunner.HTTPStub.stub(fn conn ->
        Req.Test.html(conn, """
        <meta property="og:title" content="Princeton&#8217;s &#x41;rchive &lt;1&gt; &quot;q&quot;">
        <div>3 Items</div>
        """)
      end)

      assert {:ok, %{title: ~s(Princeton’s Archive <1> "q"), item_count: 3}} =
               DC.resolve("ethiopic_manuscripts")
    end

    test "an h1 title is used when there is no og:title" do
      OcrRunner.HTTPStub.stub(fn conn ->
        Req.Test.html(conn, "<h1 class='x'>\n  <span>Comic Art</span>\n</h1><div>2 Items</div>")
      end)

      assert {:ok, %{title: "Comic Art", filter: "Comic Art"}} = DC.resolve("comic-art")
    end
  end

  test "base_url and per_page defaults" do
    assert DC.base_url() == @base
    assert DC.per_page() == 100
  end
end
