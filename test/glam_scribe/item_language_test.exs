defmodule GlamScribe.ItemLanguageTest do
  use GlamScribe.DataCase, async: true

  import GlamScribe.LibraryFixtures, only: [item!: 1]

  alias GlamScribe.{ItemLanguage, PageRouter, Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  @english """
  While Mr. Agassiz has been engaged in these investigations, the
  collections have been increasing in every direction, and the people of
  the country have shown the greatest interest in the work. It is due to
  the character of the people from whom they come to make the fullest
  acknowledgment of their generosity, and of the help they have given us
  at every step of the journey up the river.
  """

  @classified %{
    "scripts" => ["latin"],
    "material" => "printed",
    "layout" => "simple",
    "has_text" => true,
    "rotate" => 0
  }

  # a route as a volunteer's sort stores it, with no catalog language
  defp sorted(language \\ nil) do
    @classified
    |> PageRouter.decide(nil, :volunteer, language)
    |> GlamScribe.Evals.json_safe()
    |> Map.put("routed_by", "tab")
  end

  defp page!(item, i, attrs) do
    Repo.insert!(
      struct(
        %Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/p#{i}",
          status: "offered",
          route: sorted()
        },
        attrs
      )
    )
  end

  defp book(route \\ %{"direction" => "ltr"}),
    do: item!(id: "book-#{System.unique_integer([:positive])}", pages: 0, route: route)

  test "an English reading on a book whose record names no language re-routes its waiting pages" do
    item = book()
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    later = DateTime.add(now, 600)
    earlier = DateTime.add(now, -600)

    read = page!(item, 0, status: "leased", leased_by: "tab", lease_expires_at: later)
    waiting = page!(item, 1, [])
    lapsed = page!(item, 2, leased_by: "gone", lease_expires_at: earlier)
    leased = page!(item, 3, status: "leased", leased_by: "bob", lease_expires_at: later)

    chosen =
      page!(item, 4, route: %{"pipeline" => "chandra-page", "routed_by" => "operator"})

    blank = page!(item, 5, route: Map.put(sorted(), "pipeline", "none"))
    half = page!(item, 6, [])

    Repo.insert!(%Contribution{
      page_id: half.id,
      worker: "ann",
      text: "x",
      pipeline: "chandra-page"
    })

    gold = page!(item, 7, gold_text: "truth")

    unchanged = [leased, chosen, blank, half, gold]

    assert {:ok, %{status: "accepted"}} =
             Volunteer.submit("tab", read.id, %{
               text: @english,
               pipeline: read.route["pipeline"],
               provenance: %{}
             })

    item = Repo.get!(Item, item.id)
    assert item.route["language"] == "English" and item.route["language_source"] == "text"
    assert item.route["direction"] == "ltr"

    english = sorted("English")
    refute english["pipeline"] == sorted()["pipeline"] and english["reason"] == sorted()["reason"]

    for p <- [waiting, lapsed], do: assert(Repo.reload!(p).route == english)
    for p <- unchanged, do: assert(Repo.reload!(p).route == p.route)

    # it's known now: nothing more to do
    assert ItemLanguage.update(item.id) == :unchanged
  end

  test "a catalog language stands, and too little text or no item changes nothing" do
    catalogued = book(%{"language" => "French"})
    page!(catalogued, 0, status: "done", text: @english)
    assert ItemLanguage.update(catalogued.id) == :unchanged
    assert Repo.get!(Item, catalogued.id).route["language"] == "French"

    short = book()
    page!(short, 0, status: "done", text: "A few words.")
    page!(short, 1, status: "done", text: "")
    assert ItemLanguage.update(short.id) == :unchanged
    refute Repo.get!(Item, short.id).route["language"]

    # several short pages together are enough
    for i <- 2..6, do: page!(short, i, status: "done", text: String.slice(@english, 0, 90))
    assert {:ok, "English", 0} = ItemLanguage.update(short.id)

    assert ItemLanguage.update("no-such-item") == :unchanged
  end
end
