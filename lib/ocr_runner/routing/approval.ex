defmodule OcrRunner.Routing.Approval do
  @moduledoc "One approved routing choice for a kind of page (`OcrRunner.RoutingPolicy`)."
  use Ecto.Schema

  schema "routing_approvals" do
    field :cell_id, :string
    field :accurate, :string
    field :volunteer, :string
    field :read, :map
    field :evidence, :map, default: %{}
    field :approved_by, :string
    timestamps(updated_at: false)
  end
end
