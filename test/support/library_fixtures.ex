defmodule GlamScribe.LibraryFixtures do
  @moduledoc """
  Builders for library items and pages in tests, including large ones
  (pages are bulk-inserted, so a 1,500-page item is cheap).
  """

  alias GlamScribe.Repo
  alias GlamScribe.Library.{Item, Page}

  @doc """
  Insert an item with `pages` pages, the first `done` of them done.

  Options: `:id`, `:label`, `:language` (metadata "Language"), `:metadata`,
  `:pipeline`, `:route`, `:inserted_at`, `:status`, `:pages` (default 2),
  `:done` (default 0), `:text` (fun index -> text for done pages).
  """
  def item!(opts \\ []) do
    id = Keyword.get_lazy(opts, :id, fn -> "item-#{System.unique_integer([:positive])}" end)
    n = Keyword.get(opts, :pages, 2)
    done = Keyword.get(opts, :done, 0)
    at = Keyword.get(opts, :inserted_at, ~N[2026-01-01 00:00:00])

    metadata =
      opts
      |> Keyword.get(:metadata, %{})
      |> then(fn md ->
        case Keyword.get(opts, :language) do
          nil -> md
          l -> Map.put(md, "Language", l)
        end
      end)

    Repo.insert!(%Item{
      id: id,
      label: Keyword.get(opts, :label, "Item #{id}"),
      manifest_url: "https://example.org/#{id}/manifest",
      metadata: metadata,
      pipeline: Keyword.get(opts, :pipeline),
      route: Keyword.get(opts, :route, %{}),
      status: Keyword.get(opts, :status, "processing"),
      page_count: n,
      inserted_at: at,
      updated_at: at
    })

    pages!(id, n, done, Keyword.get(opts, :text, &"Text of page #{&1 + 1}"), at)
    Repo.get!(Item, id)
  end

  defp pages!(_id, 0, _done, _text, _at), do: :ok

  defp pages!(id, n, done, text, at) do
    0..(n - 1)
    |> Enum.map(fn i ->
      status = if i < done, do: "done", else: "pending"

      %{
        item_id: id,
        canvas_index: i,
        label: "p#{i + 1}",
        image_service: "https://iiif.example.org/iiif/2/#{id}-#{i}",
        width: 1000,
        height: 1500,
        status: status,
        text: if(status == "done", do: text.(i)),
        inserted_at: at,
        updated_at: at
      }
    end)
    |> Enum.chunk_every(2000)
    |> Enum.each(&Repo.insert_all(Page, &1))
  end
end
