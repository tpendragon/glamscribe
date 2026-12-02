defmodule GlamScribe.Volunteer.Contribution do
  @moduledoc "One worker's OCR result for one page, with provenance."
  use Ecto.Schema
  import Ecto.Changeset

  schema "contributions" do
    belongs_to :page, GlamScribe.Library.Page
    field :worker, :string
    field :pipeline, :string
    field :text, :string
    field :regions, {:array, :map}, default: []
    field :provenance, :map, default: %{}
    field :status, :string, default: "submitted"
    field :agreement_cer, :float
    timestamps()
  end

  @statuses ~w(submitted accepted rejected superseded disputed gold)

  def changeset(c, attrs) do
    c
    |> cast(attrs, [:text, :regions, :provenance, :pipeline, :status, :agreement_cer])
    |> validate_required([:text])
    |> validate_length(:text, max: GlamScribe.Volunteer.Submission.max_text())
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint([:page_id, :worker])
  end
end
