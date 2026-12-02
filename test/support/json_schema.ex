defmodule GlamScribe.JSONSchema do
  @moduledoc """
  A tiny JSON Schema (2020-12) validator for the keywords our published
  schemas use: `type` (string or list), `const`, `enum`, `pattern`,
  `minLength`, `minimum`, `maximum`, `items`, `minItems`, `maxItems`,
  `properties`, `required`, `additionalProperties: false`, and local
  `$ref`s (`#/$defs/...`). Any other keyword raises, so a schema can't
  silently rely on something this doesn't check.

  (A full validator dependency for one schema in tests isn't worth it.)
  """

  @annotations ~w($schema $id $defs title description)
  @supported ~w(type const enum pattern minLength minimum maximum items minItems maxItems
                properties required additionalProperties $ref)

  @doc "`:ok` or `{:error, [\"path: message\", ...]}`."
  def validate(root, value) do
    case check(root, root, value, "$") do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp check(root, %{"$ref" => "#/$defs/" <> name}, value, path),
    do: check(root, Map.fetch!(root["$defs"], name), value, path)

  defp check(root, schema, value, path) do
    unknown = Map.keys(schema) -- (@annotations ++ @supported)
    if unknown != [], do: raise(ArgumentError, "unsupported keywords #{inspect(unknown)}")

    Enum.flat_map(schema, fn {k, v} -> keyword(root, k, v, value, path, schema) end)
  end

  defp keyword(_root, "type", types, value, path, _) do
    if Enum.any?(List.wrap(types), &type?(&1, value)),
      do: [],
      else: ["#{path}: expected #{inspect(types)}, got #{inspect(value)}"]
  end

  defp keyword(_, "const", c, value, path, _),
    do: if(value == c, do: [], else: ["#{path}: expected #{inspect(c)}"])

  defp keyword(_, "enum", list, value, path, _),
    do: if(value in list, do: [], else: ["#{path}: #{inspect(value)} not in #{inspect(list)}"])

  defp keyword(_, "pattern", re, value, path, _) when is_binary(value) do
    if Regex.match?(Regex.compile!(re, "u"), value),
      do: [],
      else: ["#{path}: #{inspect(value)} doesn't match #{re}"]
  end

  defp keyword(_, "minLength", n, value, path, _) when is_binary(value),
    do: if(String.length(value) >= n, do: [], else: ["#{path}: shorter than #{n}"])

  defp keyword(_, "minimum", n, value, path, _) when is_number(value),
    do: if(value >= n, do: [], else: ["#{path}: below #{n}"])

  defp keyword(_, "maximum", n, value, path, _) when is_number(value),
    do: if(value <= n, do: [], else: ["#{path}: above #{n}"])

  defp keyword(_, "minItems", n, value, path, _) when is_list(value),
    do: if(length(value) >= n, do: [], else: ["#{path}: fewer than #{n} items"])

  defp keyword(_, "maxItems", n, value, path, _) when is_list(value),
    do: if(length(value) <= n, do: [], else: ["#{path}: more than #{n} items"])

  defp keyword(root, "items", schema, value, path, _) when is_list(value) do
    value
    |> Enum.with_index()
    |> Enum.flat_map(fn {v, i} -> check(root, schema, v, "#{path}[#{i}]") end)
  end

  defp keyword(root, "properties", props, value, path, _) when is_map(value) do
    Enum.flat_map(props, fn {k, s} ->
      if Map.has_key?(value, k), do: check(root, s, value[k], "#{path}.#{k}"), else: []
    end)
  end

  defp keyword(_, "required", keys, value, path, _) when is_map(value),
    do: for(k <- keys, not Map.has_key?(value, k), do: "#{path}: missing #{k}")

  defp keyword(_, "additionalProperties", false, value, path, schema) when is_map(value) do
    allowed = Map.keys(schema["properties"] || %{})
    for k <- Map.keys(value), k not in allowed, do: "#{path}: unexpected key #{k}"
  end

  defp keyword(_, k, _, _, _, _) when k in @supported or k in @annotations, do: []

  defp type?("string", v), do: is_binary(v)
  defp type?("integer", v), do: is_integer(v)
  defp type?("number", v), do: is_number(v)
  defp type?("boolean", v), do: is_boolean(v)
  defp type?("null", v), do: is_nil(v)
  defp type?("array", v), do: is_list(v)
  defp type?("object", v), do: is_map(v)
end
