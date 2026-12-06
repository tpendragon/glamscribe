defmodule GlamScribe.Repo.Migrations.CreateSearchSegments do
  @moduledoc """
  IIIF Content Search within an item (`GlamScribe.Search`): each finished
  page's annotation texts, as written and folded (`GlamScribe.Search.Fold`).
  Kept up to date when an item is searched: a page whose `updated_at` or the
  index format (`rev`) differs from its segments' is indexed again.
  """
  use Ecto.Migration

  def change do
    create table(:search_segments) do
      add :item_id, references(:items, type: :string, on_delete: :delete_all), null: false
      add :page_id, references(:pages, on_delete: :delete_all), null: false
      add :canvas_index, :integer, null: false
      # the source manifest's canvas id, for hits on the source's canvases
      add :canvas_id, :text
      # reading order within the page
      add :ord, :integer, null: false
      # the annotation's id suffix: "r3" or "page"; "" marks a page with no text
      add :anno_key, :text, null: false
      add :x, :integer
      add :y, :integer
      add :w, :integer
      add :h, :integer
      add :text, :text, null: false
      add :folded, :text, null: false
      add :page_updated_at, :naive_datetime, null: false
      add :rev, :integer, null: false
    end

    create unique_index(:search_segments, [:page_id, :ord])
    create index(:search_segments, [:item_id, :canvas_index, :ord])
  end
end
