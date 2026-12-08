defmodule GlamScribe.Library.Item do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  schema "items" do
    field :label, :string
    field :manifest_url, :string
    field :metadata, :map, default: %{}
    field :viewing_direction, :string
    field :pipeline, :string
    field :status, :string, default: "pending"
    field :page_count, :integer, default: 0
    field :route, :map, default: %{}
    # the holding library's page for the item, and the archive holding it,
    # from its source manifest (GlamScribe.IIIF.Attribution)
    field :homepage, :string
    field :holding, :string
    # maintained by database triggers/generated columns (see the
    # LibraryBrowsing migration); never written from Elixir
    field :pages_done, :integer, default: 0, writable: :never
    field :ocr_state, :string, writable: :never
    field :progress_bp, :integer, default: 0, writable: :never
    field :sort_title, :string, writable: :never
    field :languages, {:array, :string}, writable: :never
    # when its published OCR (its done pages' text and regions) last
    # changed, and first appeared; kept by a trigger on pages (see the
    # AddTextChangedAtToItems migration, GlamScribe.Discovery)
    field :text_changed_at, :utc_datetime_usec, writable: :never
    field :text_created_at, :utc_datetime_usec, writable: :never
    has_many :pages, GlamScribe.Library.Page
    # set at ingest from the manifest URL's host (GlamScribe.Institutions)
    belongs_to :institution, GlamScribe.Library.Institution

    many_to_many :collections, GlamScribe.Library.Collection, join_through: "collection_items"
    timestamps()
  end

  def changeset(item, attrs) do
    item
    |> cast(attrs, [
      :id,
      :label,
      :manifest_url,
      :metadata,
      :viewing_direction,
      :pipeline,
      :status,
      :page_count,
      :route
    ])
    |> validate_required([:id, :manifest_url])
  end
end
