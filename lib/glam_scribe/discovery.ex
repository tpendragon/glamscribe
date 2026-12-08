defmodule GlamScribe.Discovery do
  @moduledoc """
  What IIIF Change Discovery 1.0 (`GlamScribeWeb.DiscoveryController`)
  lists: every item whose published OCR has ever changed, once each, at its
  latest change, oldest first.

  An item's change time is `items.text_changed_at`, kept by a database
  trigger on `pages` whenever a page becomes `done`, stops being `done`, or
  a `done` page's text or regions change (the AddTextChangedAtToItems
  migration), so every code path that writes page text keeps it without
  calling anything here. An item stays listed after all its text is rolled
  back (an `Update`: its text changed, to none). Deleted items
  (`GlamScribe.Library.delete_item/1`) just drop out of the list; no
  `Delete` is kept for them.

  The activity is a `Create` when the item's text has changed only once
  (`text_created_at == text_changed_at`), else an `Update`.

  Pages are fixed-size slices by position in `(text_changed_at, id)` order,
  read by offset on that index. An item that changes again moves to the end,
  so earlier positions shift down: a harvester walking back from the last
  page may see an item twice, but never misses one.
  """

  import Ecto.Query

  alias GlamScribe.Repo
  alias GlamScribe.Library.{Institution, Item}

  @page_size 1000

  @doc "Activities per page, unless the application sets `:discovery_page_size`."
  def page_size, do: Application.get_env(:glam_scribe, :discovery_page_size, @page_size)

  @doc """
  The approved institution with this registrable domain (any case), or nil
  (unknown, pending or rejected).
  """
  def institution(domain) when is_binary(domain) do
    Repo.one(
      from i in Institution,
        where: i.domain == ^String.downcase(domain) and i.status == "approved"
    )
  end

  @doc "How many items are listed (`scope`: `:all` or an institution)."
  def count(scope), do: Repo.one(from(i in listed(scope), select: count(i.id)))

  @doc """
  Page `n` (0-based) of `scope`'s activities, `size` a page, oldest first:
  `%{id, manifest_url, type, end_time}` maps, `type` `"Create"` or `"Update"`.
  """
  def page(scope, n, size \\ page_size())
      when is_integer(n) and n >= 0 and is_integer(size) and size > 0 do
    from(i in listed(scope),
      order_by: [asc: i.text_changed_at, asc: i.id],
      offset: ^(n * size),
      limit: ^size,
      select: %{
        id: i.id,
        manifest_url: i.manifest_url,
        end_time: i.text_changed_at,
        created: i.text_created_at
      }
    )
    |> Repo.all()
    |> Enum.map(fn a ->
      type = if a.created == a.end_time, do: "Create", else: "Update"
      a |> Map.delete(:created) |> Map.put(:type, type)
    end)
  end

  @doc "The number of pages for `total` items (at least one, so `last` always exists)."
  def page_count(total, size \\ page_size()), do: max(div(total + size - 1, size), 1)

  # hidden gold items are never published
  defp listed(:all),
    do: from(i in Item, where: not is_nil(i.text_changed_at) and coalesce(i.status, "") != "gold")

  defp listed(%Institution{id: id}), do: from(i in listed(:all), where: i.institution_id == ^id)
end
