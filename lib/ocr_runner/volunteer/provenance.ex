defmodule OcrRunner.Volunteer.Provenance do
  @moduledoc """
  What a worker may say about how it produced a reading. It is merged into
  `page.stats` when the reading is accepted, so it is an allowlist of keys
  and types (the keys `OcrRunner.Dataset` publishes, plus what the browser
  and command-line workers report). Unknown keys are dropped; a known key
  with the wrong type makes the submission invalid.

  The route a worker echoes back is ignored: the coordinator records the
  page's own route.

    * command-line worker (`OcrRunner.Volunteer.Client.provenance/1`):
      `client`, `models`, `layout_model`, `elapsed_ms`, `tiers_used`, `flagged`
    * browser worker (`browser_worker/worker.js`): `runtime`, `model`,
      `device`, `dtype`, `elapsed_ms`, `image_size`, `new_tokens`, `read`,
      `layout_model`, `layout_ms`, `layout_device`
  """
  use Ecto.Schema
  import Ecto.Changeset
  import OcrRunner.Volunteer.Embedded

  @strings [:client, :runtime, :model, :device, :dtype, :layout_model, :layout_device]

  @primary_key false
  embedded_schema do
    for f <- @strings, do: field(f, :string)
    field :elapsed_ms, OcrRunner.Volunteer.Number
    field :layout_ms, OcrRunner.Volunteer.Number
    field :new_tokens, :integer
    field :flagged, :integer
    field :image_size, {:array, :integer}
    field :models, {:array, :map}
    field :tiers_used, {:map, :integer}
    field :read, :map
  end

  @read %{
    "max_side" => &__MODULE__.int?/1,
    "page_max_side" => &__MODULE__.int?/1,
    "max_pixels" => &__MODULE__.int?/1,
    "max_new_tokens" => &__MODULE__.int?/1,
    "mode" => &__MODULE__.short_string?/1,
    "whole_page" => &__MODULE__.bool?/1
  }

  @model_ref %{
    "name" => &__MODULE__.short_string?/1,
    "backend" => &__MODULE__.short_string?/1,
    "weights" => &__MODULE__.short_string?/1
  }

  defdelegate int?(v), to: OcrRunner.Volunteer.Embedded
  defdelegate bool?(v), to: OcrRunner.Volunteer.Embedded
  defdelegate short_string?(v), to: OcrRunner.Volunteer.Embedded

  @doc "The keys this schema knows (strings)."
  def keys, do: __schema__(:fields) |> Enum.map(&to_string/1)

  def changeset(prov, params) do
    prov
    |> cast(stringify(params), __schema__(:fields), empty_values: [])
    |> then(fn cs -> Enum.reduce(@strings, cs, &validate_length(&2, &1, max: 100)) end)
    |> validate_number(:elapsed_ms, greater_than_or_equal_to: 0)
    |> validate_number(:layout_ms, greater_than_or_equal_to: 0)
    |> validate_number(:new_tokens, greater_than_or_equal_to: 0)
    |> validate_number(:flagged, greater_than_or_equal_to: 0)
    |> validate_length(:image_size, is: 2)
    |> validate_length(:models, max: 20)
    |> validate_models()
    |> validate_change(:tiers_used, fn :tiers_used, m ->
      if map_size(m) > 20, do: [tiers_used: "has more than 20 entries"], else: []
    end)
    |> validate_typed_map(:read, @read)
    # timings are whole milliseconds, as the local pipeline records them
    |> update_change(:elapsed_ms, &round/1)
    |> update_change(:layout_ms, &round/1)
  end

  defp validate_models(cs) do
    case fetch_change(cs, :models) do
      {:ok, models} ->
        models = Enum.map(models, &stringify/1)

        if Enum.all?(models, fn m -> Enum.all?(@model_ref, fn {k, ok?} -> m[k] == nil or ok?.(m[k]) end) end),
          do: put_change(cs, :models, Enum.map(models, &(&1 |> Map.take(Map.keys(@model_ref)) |> drop_nils()))),
          else: add_error(cs, :models, "must be a list of {name, backend, weights} strings")

      :error ->
        cs
    end
  end

  defp drop_nils(m), do: m |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()

  @doc "Validated provenance as a string-keyed map (`{:ok, map}` or `{:error, changeset}`)."
  def validate(nil), do: {:ok, %{}}

  def validate(params) when is_map(params) do
    cs = changeset(%__MODULE__{}, params)
    if cs.valid?, do: {:ok, cs |> apply_changes() |> to_map()}, else: {:error, cs}
  end

  def validate(_), do: {:error, :invalid}
end
