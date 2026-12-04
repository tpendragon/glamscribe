defmodule GlamScribe.Volunteer.Submission do
  @moduledoc """
  A worker's OCR result for one page (`POST /api/v1/leases/:page_id`),
  validated before anything is stored: `text` (required, at most
  #{200_000} characters; empty for a page with no text on it, such as a
  blank sheet or a picture), `pipeline` (required; must be the leased route's,
  checked by `GlamScribe.Volunteer.submit/4`), at most 500 `regions`
  (`GlamScribe.Volunteer.Region`, boxes within the page) and `provenance`
  (`GlamScribe.Volunteer.Provenance`).
  """
  use Ecto.Schema
  import Ecto.Changeset
  import GlamScribe.Volunteer.Embedded

  alias GlamScribe.Volunteer.{Provenance, Region}

  @max_text 200_000
  @max_regions 500

  @primary_key false
  embedded_schema do
    field :text, :string
    field :pipeline, :string
    embeds_many :regions, Region
    embeds_one :provenance, Provenance
  end

  def max_text, do: @max_text
  def max_regions, do: @max_regions

  @doc "`{width, height}` of a page for region bounds, or nil."
  def bounds(%{width: w, height: h}) when is_integer(w) and is_integer(h), do: {w, h}
  def bounds(_), do: nil

  def changeset(params, bounds \\ nil) do
    params = stringify(params)
    # absent (or null) means none
    params = params |> default("regions", []) |> default("provenance", %{})

    %__MODULE__{}
    # (an empty text is a reading: a blank sheet, a picture)
    |> cast(params, [:text, :pipeline], empty_values: [nil])
    |> validate_present(:text)
    |> validate_required([:pipeline])
    |> validate_length(:text, max: @max_text)
    |> validate_length(:pipeline, max: 100)
    |> cast_regions(bounds)
    |> cast_provenance()
  end

  @doc """
  `field` must be given (an empty string counts): unlike `validate_required/2`,
  which takes "" and whitespace for missing.
  """
  def validate_present(cs, field) do
    if is_nil(get_field(cs, field)),
      do: add_error(cs, field, "can't be blank", validation: :required),
      else: cs
  end

  defp cast_provenance(cs) do
    if is_map(cs.params["provenance"]),
      do: cast_embed(cs, :provenance),
      else: add_error(cs, :provenance, "must be an object")
  end

  defp default(params, key, value) do
    if is_nil(params[key]), do: Map.put(params, key, value), else: params
  end

  defp cast_regions(cs, bounds) do
    case cs.params["regions"] do
      list when not is_list(list) ->
        add_error(cs, :regions, "must be a list")

      list when length(list) > @max_regions ->
        add_error(cs, :regions, "has more than #{@max_regions} regions")

      list ->
        if Enum.all?(list, &is_map/1),
          do: cast_embed(cs, :regions, with: &Region.changeset(&1, &2, bounds)),
          else: add_error(cs, :regions, "must be a list of objects")
    end
  end

  @doc """
  Validate `params` for a page (`bounds/1`). Returns `{:ok, attrs}` with
  string keys (`text`, `pipeline`, `regions`, `provenance`) ready for a
  `Contribution`, or `{:error, changeset}`.
  """
  def validate(params, bounds \\ nil) do
    cs = changeset(params, bounds)

    if cs.valid? do
      s = apply_changes(cs)

      {:ok,
       %{
         "text" => s.text,
         "pipeline" => s.pipeline,
         "regions" => Enum.map(s.regions, &to_map/1),
         "provenance" => if(s.provenance, do: to_map(s.provenance), else: %{})
       }}
    else
      {:error, cs}
    end
  end

  @doc "Errors as a JSON-friendly map (nested for regions: `%{regions: [%{}, %{bbox: [...]}]}`)."
  def errors(cs), do: traverse_errors(cs, fn {msg, opts} -> interpolate(msg, opts) end)

  defp interpolate(msg, opts) do
    Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
      opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
    end)
  end
end
