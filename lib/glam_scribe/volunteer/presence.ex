defmodule GlamScribe.Volunteer.Presence do
  @moduledoc """
  The last time each worker asked for work, and what it said it hosts:
  `pipelines` (the routed pipelines it can run) and `tasks` ("route", "ocr").
  """
  use Ecto.Schema

  @primary_key {:worker, :string, autogenerate: false}
  schema "volunteer_presence" do
    field :pipelines, {:array, :string}, default: []
    field :tasks, {:array, :string}, default: []
    field :seen_at, :utc_datetime
  end
end
