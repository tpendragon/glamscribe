defmodule GlamScribe.Volunteer.Number do
  @moduledoc """
  An Ecto type for a JSON number, kept as sent (integer or float). Anything
  else (strings, maps, lists, booleans) fails to cast. Used by the embedded
  schemas that validate volunteer submissions.
  """
  use Ecto.Type

  def type, do: :float

  def cast(n) when is_number(n), do: {:ok, n}
  def cast(_), do: :error

  def load(n) when is_number(n), do: {:ok, n}
  def load(_), do: :error

  def dump(n) when is_number(n), do: {:ok, n}
  def dump(_), do: :error
end
