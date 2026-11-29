defmodule OcrRunner.Volunteer.Account do
  @moduledoc """
  A volunteer's worker token. The bearer token is shown once when it's
  made; only its SHA-256 is stored, so a database leak doesn't leak
  working tokens.

  Self-registered tokens (`/contribute`) only lease work for pipelines
  that run in a browser. `admin_issued` tokens (made by an admin on
  `/admin`, `issued_by` their email) may also lease pages for the
  command-line worker's non-browser pipelines.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "volunteer_accounts" do
    field :name, :string
    field :token_hash, :string
    field :admin_issued, :boolean, default: false
    field :issued_by, :string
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
