defmodule GlamScribe.ItemLanguage do
  @moduledoc """
  An item's language from its own text, when its catalog record names none.

  Routing picks a model by language within the Latin script (English print
  to LightOn 1B, Latin manuscripts, ...; `GlamScribe.RoutingPolicy`), from
  the catalog language on the item's route. A record without one (Brown's,
  for instance) sends every page to the generic print route. So once some
  of the item's pages are read, `update/1` detects the language from their
  text (`GlamScribe.LanguageDetection`), stores it on the item's route as a
  catalog language would be (`"language_source" => "text"`), and routes
  again the pages that are sorted but not yet being read.

  A catalog language is never replaced, and a detected one is kept.
  """

  import Ecto.Query
  require Logger

  alias GlamScribe.{LanguageDetection, PageRouter, Repo}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  # how many read pages to take the text from (the most recently finished)
  @sample_pages 5

  @doc """
  Detect and store `item_id`'s language if it has none. Returns
  `{:ok, language, rerouted_page_count}` or `:unchanged`.
  """
  def update(item_id, now \\ DateTime.utc_now()) do
    with %Item{} = item <- Repo.get(Item, item_id),
         nil <- language(item),
         {:ok, language} <- LanguageDetection.detect(sample(item.id)) do
      {:ok, n} =
        Repo.transaction(fn ->
          route =
            Map.merge(item.route || %{}, %{"language" => language, "language_source" => "text"})

          item |> Ecto.Changeset.change(route: route) |> Repo.update!()
          reroute(%{item | route: route}, now)
        end)

      Logger.info("item #{item.id}: language #{language} from its text; #{n} pages rerouted")
      {:ok, language, n}
    else
      _ -> :unchanged
    end
  end

  defp language(%Item{route: %{"language" => l}}) when is_binary(l) and l != "", do: l
  defp language(_), do: nil

  # the text of the item's most recently finished pages (hidden test pages
  # aside): later calls see new pages, so a book whose first pages are
  # front matter is detected once its text begins
  defp sample(item_id) do
    from(p in Page,
      where:
        p.item_id == ^item_id and p.status == "done" and is_nil(p.gold_text) and
          not is_nil(p.text) and p.text != "",
      order_by: [desc: p.updated_at, desc: p.id],
      limit: @sample_pages,
      select: p.text
    )
    |> Repo.all()
    |> Enum.join("\n\n")
  end

  # pages sorted by a volunteer's router and waiting for a reader: not one
  # being read (a live lease), with a reading already (its next reading
  # must be by the same model), chosen by hand for the item, or with no
  # text to read
  defp reroute(item, now) do
    catalog = %{language: item.route["language"], metadata: item.metadata}
    read = from(c in Contribution, where: c.status != "superseded", select: c.page_id)

    from(p in Page,
      where:
        p.item_id == ^item.id and p.status == "offered" and is_nil(p.gold_text) and
          not is_nil(p.route) and (is_nil(p.leased_by) or p.lease_expires_at < ^now) and
          p.id not in subquery(read),
      lock: "FOR UPDATE SKIP LOCKED"
    )
    |> Repo.all()
    |> Enum.reject(&(&1.route["routed_by"] == "operator" or &1.route["pipeline"] == "none"))
    |> Enum.count(fn page ->
      route = PageRouter.redecide(page.route, :volunteer, catalog)

      if route != page.route do
        page |> Ecto.Changeset.change(route: route) |> Repo.update!()
      end
    end)
  end
end
