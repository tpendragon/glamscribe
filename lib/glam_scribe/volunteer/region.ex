defmodule GlamScribe.Volunteer.Region do
  @moduledoc """
  A region in a volunteer's submission: a layout box in the page's
  full-resolution pixels (`[x1, y1, x2, y2]`), its label and reading order,
  and (in region mode) the text read from it. Every field is typed and
  capped; unknown keys are dropped.

  `bounds` is `{width, height}` of the page when known: boxes must lie
  within it (with a small margin for rounding). Without it, coordinates
  only have to be sane (0..#{100_000}).
  """
  use Ecto.Schema
  import Ecto.Changeset
  import GlamScribe.Volunteer.Embedded

  alias GlamScribe.Volunteer.Attempt

  @max_text 50_000
  @max_coord 100_000

  @primary_key false
  embedded_schema do
    field :bbox, {:array, GlamScribe.Volunteer.Number}
    field :label, :string
    field :raw_label, :string
    field :score, GlamScribe.Volunteer.Number
    field :order, :integer
    field :text, :string
    field :model, :string
    field :tier, :integer
    field :flags, {:array, :string}
    field :area, GlamScribe.Volunteer.Number
    embeds_many :attempts, Attempt
  end

  def max_text, do: @max_text

  def changeset(region, params, bounds \\ nil) do
    region
    |> cast(
      stringify(params),
      [:bbox, :label, :raw_label, :score, :order, :text, :model] ++
        [:tier, :flags, :area],
      empty_values: []
    )
    |> validate_required([:bbox, :label])
    |> validate_bbox(bounds)
    |> validate_length(:label, max: 40)
    |> validate_length(:raw_label, max: 40)
    |> validate_number(:score, greater_than_or_equal_to: 0, less_than_or_equal_to: 1)
    |> validate_number(:order, greater_than_or_equal_to: -1, less_than_or_equal_to: @max_coord)
    |> validate_length(:text, max: @max_text)
    |> validate_length(:model, max: 100)
    |> validate_number(:tier, greater_than_or_equal_to: 0, less_than_or_equal_to: 20)
    |> validate_short_strings(:flags, 20, 40)
    |> validate_number(:area, greater_than_or_equal_to: 0, less_than_or_equal_to: 1.01)
    |> validate_attempts()
  end

  defp validate_attempts(cs) do
    case Map.get(cs.params, "attempts") do
      nil ->
        cs

      list when is_list(list) and length(list) <= 10 ->
        if Enum.all?(list, &is_map/1),
          do: cast_embed(cs, :attempts),
          else: add_error(cs, :attempts, "must be a list of objects")

      _ ->
        add_error(cs, :attempts, "must be a list of at most 10 objects")
    end
  end

  defp validate_bbox(cs, bounds) do
    validate_change(cs, :bbox, fn :bbox, bbox ->
      case bbox do
        [x1, y1, x2, y2] ->
          {max_x, max_y} = limits(bounds)
          {min_x, min_y} = {-margin(max_x), -margin(max_y)}

          cond do
            x1 > x2 or y1 > y2 -> [bbox: "must be [x1, y1, x2, y2] with x1 <= x2 and y1 <= y2"]
            x1 < min_x or y1 < min_y or x2 > max_x or y2 > max_y -> [bbox: "is outside the page"]
            true -> []
          end

        _ ->
          [bbox: "must have 4 numbers"]
      end
    end)
  end

  # the page size (+2% and 2 px for rounding and scaling), or a sane cap
  defp limits({w, h}) when is_integer(w) and is_integer(h) and w > 0 and h > 0,
    do: {w + margin(w), h + margin(h)}

  defp limits(_), do: {@max_coord, @max_coord}

  defp margin(n), do: n * 0.02 + 2
end
