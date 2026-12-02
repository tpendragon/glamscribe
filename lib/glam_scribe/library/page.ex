defmodule GlamScribe.Library.Page do
  use Ecto.Schema
  import Ecto.Changeset

  schema "pages" do
    belongs_to :item, GlamScribe.Library.Item, type: :string
    field :canvas_index, :integer
    field :canvas_id, :string
    field :label, :string
    field :image_service, :string
    field :width, :integer
    field :height, :integer
    field :status, :string, default: "pending"
    field :pipeline, :string
    field :text, :string
    field :regions, {:array, :map}, default: []
    field :stats, :map, default: %{}
    field :error, :string
    field :leased_by, :string
    field :lease_expires_at, :utc_datetime
    field :replication, :integer, default: 1
    field :gold_text, :string
    # volunteer routing decision (see GlamScribe.Volunteer.submit_route/3)
    field :route, :map
    # an untrusted "none" route waiting for a second router to agree
    field :route_proposal, :map
    has_many :contributions, GlamScribe.Volunteer.Contribution
    timestamps()
  end

  def changeset(page, attrs) do
    page
    |> cast(attrs, [
      :item_id,
      :canvas_index,
      :canvas_id,
      :label,
      :image_service,
      :width,
      :height,
      :status,
      :pipeline,
      :text,
      :regions,
      :stats,
      :error,
      :replication
    ])
    |> validate_required([:item_id, :canvas_index])
  end
end
