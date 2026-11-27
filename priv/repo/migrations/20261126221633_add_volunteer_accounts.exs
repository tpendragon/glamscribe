defmodule OcrRunner.Repo.Migrations.AddVolunteerAccounts do
  use Ecto.Migration

  def change do
    # Self-registered volunteers. Only a SHA-256 of the token is stored.
    create table(:volunteer_accounts) do
      add :name, :string, null: false
      add :token_hash, :string, null: false
      timestamps()
    end

    create unique_index(:volunteer_accounts, [:name])
    create unique_index(:volunteer_accounts, [:token_hash])
  end
end
