defmodule GlamScribe.Library.CollectionItem do
  @moduledoc "Membership of an item in a collection (an item can be in several)."
  use Ecto.Schema

  @primary_key false
  schema "collection_items" do
    belongs_to :collection, GlamScribe.Library.Collection, primary_key: true
    belongs_to :item, GlamScribe.Library.Item, type: :string, primary_key: true
    timestamps(updated_at: false)
  end
end
