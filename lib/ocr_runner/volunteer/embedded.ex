defmodule OcrRunner.Volunteer.Embedded do
  @moduledoc """
  Shared helpers for the embedded schemas that validate volunteer
  submissions (`OcrRunner.Volunteer.Submission` and friends): turning a
  validated struct back into the string-keyed map stored in jsonb, and the
  small validations they share.
  """
  import Ecto.Changeset

  @doc "A validated embedded struct as a string-keyed map, without nil fields."
  def to_map(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:__meta__)
    |> Enum.reject(fn {_, v} -> is_nil(v) end)
    |> Map.new(fn {k, v} -> {to_string(k), dump(v)} end)
  end

  defp dump(list) when is_list(list), do: Enum.map(list, &dump/1)
  defp dump(%_{} = struct), do: to_map(struct)
  defp dump(other), do: other

  @doc "Params with string keys (JSON, or atom-keyed maps from Elixir callers)."
  def stringify(%{} = params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def stringify(other), do: other

  @doc "A list-of-strings field: at most `max` entries, each at most `len` bytes."
  def validate_short_strings(cs, field, max, len) do
    validate_change(cs, field, fn ^field, list ->
      cond do
        length(list) > max -> [{field, "has more than #{max} entries"}]
        Enum.any?(list, &(byte_size(&1) > len)) -> [{field, "has an entry over #{len} bytes"}]
        true -> []
      end
    end)
  end

  @doc "A map field whose allowed keys must have values passing `type_ok?/2`; others are dropped."
  def validate_typed_map(cs, field, types) do
    case fetch_change(cs, field) do
      {:ok, map} when is_map(map) ->
        map = stringify(map)
        bad = for {k, check} <- types, Map.has_key?(map, k), not check.(map[k]), do: k

        if bad == [],
          do: put_change(cs, field, Map.take(map, Map.keys(types))),
          else: add_error(cs, field, "has invalid #{Enum.join(bad, ", ")}")

      _ ->
        cs
    end
  end

  @doc "Predicates for `validate_typed_map/3`."
  def int?(v), do: is_integer(v)
  def num?(v), do: is_number(v)
  def bool?(v), do: is_boolean(v)
  def short_string?(v), do: is_binary(v) and byte_size(v) <= 200
end
