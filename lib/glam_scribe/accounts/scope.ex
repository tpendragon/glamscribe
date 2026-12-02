defmodule GlamScribe.Accounts.Scope do
  @moduledoc """
  The caller of a request or LiveView (Phoenix 1.8 `current_scope`):
  `email` of the signed-in admin (or `nil`) and whether they're an
  `admin?`. Anonymous visitors get `%Scope{}`.
  """
  defstruct email: nil, admin?: false

  @type t :: %__MODULE__{email: String.t() | nil, admin?: boolean()}

  @doc "Whether the scope (or a missing one) is an admin's."
  def admin?(%__MODULE__{admin?: true}), do: true
  def admin?(_), do: false
end
