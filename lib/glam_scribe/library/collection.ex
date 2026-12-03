defmodule GlamScribe.Library.Collection do
  @moduledoc """
  A collection on digital-collections.princeton.edu queued for OCR.

  `filter` is the site's collection facet value, used to page through the
  collection's search results. The counters track the latest run; the
  virtual fields are filled by `GlamScribe.Library.list_collections/0`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(queued running done error)

  schema "collections" do
    field :slug, :string
    field :title, :string
    field :source_url, :string
    field :filter, :string
    field :status, :string, default: "queued"
    field :item_count, :integer, default: 0
    field :ingested_count, :integer, default: 0
    field :skipped_count, :integer, default: 0
    field :failed_count, :integer, default: 0
    field :next_page, :integer, default: 1
    field :error, :string
    field :completed_at, :utc_datetime
    # where the current download export lives (GlamScribe.CollectionExports)
    field :export_machine, :string
    field :export_node, :string

    # filled by Library.list_collections/0
    field :items, :integer, virtual: true, default: 0
    field :items_done, :integer, virtual: true, default: 0
    field :pages, :integer, virtual: true, default: 0
    field :pages_done, :integer, virtual: true, default: 0

    many_to_many :library_items, GlamScribe.Library.Item, join_through: "collection_items"
    timestamps()
  end

  def statuses, do: @statuses

  def changeset(collection, attrs) do
    collection
    |> cast(attrs, [
      :slug,
      :title,
      :source_url,
      :filter,
      :status,
      :item_count,
      :ingested_count,
      :skipped_count,
      :failed_count,
      :next_page,
      :error,
      :completed_at
    ])
    |> validate_required([:slug, :filter])
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:slug)
  end

  @doc "Items handled so far in the current run."
  def processed(%__MODULE__{} = c), do: c.ingested_count + c.skipped_count + c.failed_count

  @doc "Progress of the current run, 0..100."
  def percent(%__MODULE__{status: "done"}), do: 100
  def percent(%__MODULE__{item_count: n}) when n in [0, nil], do: 0
  def percent(%__MODULE__{} = c), do: min(100, div(processed(c) * 100, c.item_count))
end
