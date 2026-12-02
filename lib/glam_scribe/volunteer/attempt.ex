defmodule GlamScribe.Volunteer.Attempt do
  @moduledoc """
  One recognition attempt on a region (the command-line worker reports
  every tier it tried; see `GlamScribe.PageProcessor`). Strictly typed:
  anything else in a submission is a 422.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import GlamScribe.Volunteer.Embedded

  @primary_key false
  embedded_schema do
    field :model, :string
    field :tier, :integer
    field :ok, :boolean
    field :flags, {:array, :string}
    field :ms, GlamScribe.Volunteer.Number
    field :tokens, :integer
    # Recognizer.confidence/1: token logprob summary
    field :confidence, :map
    field :error, :string
  end

  @confidence %{
    "mean_logprob" => &__MODULE__.num?/1,
    "low_rate" => &__MODULE__.num?/1,
    "min_logprob" => &__MODULE__.num?/1,
    "n" => &__MODULE__.int?/1
  }

  defdelegate num?(v), to: GlamScribe.Volunteer.Embedded
  defdelegate int?(v), to: GlamScribe.Volunteer.Embedded

  def changeset(attempt, params) do
    attempt
    |> cast(stringify(params), [:model, :tier, :ok, :flags, :ms, :tokens, :confidence, :error],
      empty_values: []
    )
    |> validate_length(:model, max: 100)
    |> validate_number(:tier, greater_than_or_equal_to: 0, less_than_or_equal_to: 20)
    |> validate_number(:ms, greater_than_or_equal_to: 0)
    |> validate_number(:tokens, greater_than_or_equal_to: 0)
    |> validate_short_strings(:flags, 20, 40)
    |> validate_typed_map(:confidence, @confidence)
    |> update_change(:error, &String.slice(&1, 0, 300))
  end
end
