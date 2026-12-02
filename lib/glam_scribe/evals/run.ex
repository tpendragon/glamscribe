defmodule GlamScribe.Evals.Run do
  use Ecto.Schema

  schema "eval_runs" do
    field :pipeline, :string
    field :notes, :string
    field :config, :map, default: %{}
    field :summary, :map, default: %{}
    field :status, :string, default: "running"
    has_many :results, GlamScribe.Evals.Result, foreign_key: :eval_run_id
    timestamps()
  end
end
