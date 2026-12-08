defmodule GlamScribe.Volunteer.Account do
  @moduledoc """
  A volunteer's worker token. The bearer token is shown once when it's
  made; only its SHA-256 is stored, so a database leak doesn't leak
  working tokens.

  Self-registered tokens (`/contribute`) only lease work for pipelines
  that run in a browser. `admin_issued` tokens (made by an admin on
  `/admin`, `issued_by` their email) may also lease pages for the
  command-line worker's non-browser pipelines.

  An admin can suspend an account (`suspended_at`): its token is refused
  until it is unsuspended. Names that look official (`reserved_names/0`,
  case-insensitive, ignoring spaces, dots, dashes and underscores) can't be
  taken.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "volunteer_accounts" do
    field :name, :string
    field :token_hash, :string
    field :admin_issued, :boolean, default: false
    field :issued_by, :string
    # suspended accounts' tokens no longer authenticate
    field :suspended_at, :utc_datetime
    field :suspended_by, :string
    timestamps()
  end

  def changeset(account, attrs) do
    account
    |> cast(attrs, [:name])
    |> update_change(:name, &String.trim/1)
    |> validate_required([:name], message: "Enter a name.")
    |> validate_length(:name, min: 2, max: 40, message: "Use 2 to 40 characters.")
    |> validate_format(:name, ~r/^[\p{L}\p{N} ._-]+$/u,
      message: "Use only letters, numbers, spaces, dots, dashes and underscores."
    )
    |> validate_change(:name, fn :name, name ->
      if reserved?(name), do: [name: "That name is reserved."], else: []
    end)
    |> unique_constraint(:name, message: "That name is taken.")
  end

  @reserved ~w(admin administrator administrators root system sysadmin moderator mod
               staff support operator owner princeton library librarian ocr ocrrunner glamscribe
               coordinator official volunteer)

  @doc "Names nobody may register (plus `:reserved_names` in the Volunteer config)."
  def reserved_names do
    extra =
      :glam_scribe
      |> Application.get_env(GlamScribe.Volunteer, [])
      |> Keyword.get(:reserved_names, [])

    Enum.map(@reserved ++ extra, &normalize/1)
  end

  @doc "Whether `name` is (a spelling of) a reserved name."
  def reserved?(name) when is_binary(name), do: normalize(name) in reserved_names()

  defp normalize(name), do: name |> String.downcase() |> String.replace(~r/[\s._-]+/u, "")

  def hash(token), do: :crypto.hash(:sha256, token) |> Base.encode16(case: :lower)
end
