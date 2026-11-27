defmodule OcrRunner.Volunteer.Account do
  @moduledoc """
  A self-registered volunteer. The bearer token is shown once at
  registration; only its SHA-256 is stored, so a database leak doesn't
  leak working tokens.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "volunteer_accounts" do
    field :name, :string
    field :token_hash, :string
    timestamps()
  end

  def changeset(account, attrs) do
    account
    |> cast(attrs, [:name])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name])
    |> validate_length(:name, min: 2, max: 40)
    |> validate_format(:name, ~r/^[\p{L}\p{N} ._-]+$/u,
      message: "letters, numbers, spaces, dots, dashes and underscores only"
    )
    |> unique_constraint(:name, message: "is taken")
  end

  def hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
end
