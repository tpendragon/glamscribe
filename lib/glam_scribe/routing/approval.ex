defmodule GlamScribe.Routing.Approval do
  @moduledoc "One approved routing choice for a kind of page (`GlamScribe.RoutingPolicy`)."
  use Ecto.Schema

  schema "routing_approvals" do
    field :cell_id, :string
    field :accurate, :string
    # how a browser reads the page when the accurate pick is a browser pipeline
    field :accurate_read, :map
    field :volunteer, :string
    field :read, :map
    field :evidence, :map, default: %{}
    field :approved_by, :string
    timestamps(updated_at: false)
  end
end
