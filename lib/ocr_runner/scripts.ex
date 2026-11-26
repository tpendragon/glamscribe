defmodule OcrRunner.Scripts do
  @moduledoc """
  The writing-system names used across routing (catalog hints, the page
  classifier's `scripts` head, work units from a coordinator).

  Strings from outside (DB JSON, HTTP) are converted through this allowlist
  rather than `String.to_existing_atom/1`, which fails in a fresh node where
  no loaded module has mentioned the atom yet.
  """

  @known ~w(latin cyrillic arabic han kana hangul greek hebrew devanagari bengali
            gurmukhi ethiopic other)a
  @by_name Map.new(@known, &{Atom.to_string(&1), &1})

  def known, do: @known

  @doc "Known script names to atoms; unknown names (and \"none\") are dropped."
  def parse(list) when is_list(list),
    do: Enum.flat_map(list, fn s -> List.wrap(@by_name[to_string(s)]) end)

  def parse(_), do: []
end
