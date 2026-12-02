defmodule GlamScribe.Evals.Result do
  use Ecto.Schema

  schema "eval_results" do
    belongs_to :eval_run, GlamScribe.Evals.Run
    field :page_key, :string
    field :category, :string
    field :cer, :float
    field :wer, :float
    field :bow_f1, :float
    field :elapsed_ms, :integer
    field :output, :string
    field :regions, {:array, :map}, default: []
    field :stats, :map, default: %{}
    timestamps()
  end
end
