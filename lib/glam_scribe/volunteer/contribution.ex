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
    # (empty text: a page with none, or whose reading was all markup or an
    # invented figure description once cleaned)
    |> cast(attrs, [:text, :regions, :provenance, :pipeline, :status, :agreement_cer],
      empty_values: [nil]
    )
    |> GlamScribe.Volunteer.Submission.validate_present(:text)
    |> validate_length(:text, max: GlamScribe.Volunteer.Submission.max_text())
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint([:page_id, :worker])
  end
end
