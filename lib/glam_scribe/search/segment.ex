defmodule GlamScribe.Search.Segment do
  @moduledoc "One annotation's text on a finished page, for search (`GlamScribe.Search`)."
  use Ecto.Schema

  schema "search_segments" do
    field :item_id, :string
    field :page_id, :integer
    field :canvas_index, :integer
    field :canvas_id, :string
    field :ord, :integer
    field :anno_key, :string
    field :x, :integer
    field :y, :integer
    field :w, :integer
    field :h, :integer
    field :text, :string
    field :folded, :string
    field :page_updated_at, :naive_datetime
    field :rev, :integer
  end
end
