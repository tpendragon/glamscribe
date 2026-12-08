defmodule GlamScribe.Library.Institution do
  @moduledoc """
  An institution whose IIIF manifests the library accepts, keyed by its
  registrable `domain` (`example.edu`; see
  `GlamScribe.Institutions.domain_for_host/1`).

  `status`: `"pending"` (someone asked for one of its manifests; nothing is
  fetched from it yet), `"approved"` (an admin approved it, or ingested one
  of its manifests), or `"rejected"`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @statuses ~w(pending approved rejected)

  schema "institutions" do
    field :domain, :string
    field :name, :string
    field :status, :string, default: "pending"
    field :approved_by, :string
    field :approved_at, :utc_datetime
    # the machine holding its current bulk download (GlamScribe.CollectionExports)
    field :export_machine, :string
    field :export_node, :string

    has_many :items, GlamScribe.Library.Item
    has_many :requests, GlamScribe.Library.ManifestRequest
    timestamps()
  end

  @doc "A new institution (domain and status are set by the caller, never cast)."
  def changeset(institution, attrs) do
    institution
    |> cast(attrs, [:name])
    # (blank names are cast to nil, which validate_required reports)
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:domain, :name])
    |> validate_length(:name, max: 120)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:domain)
  end
end
