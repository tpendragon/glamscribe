defmodule GlamScribe.Repo.Migrations.AddAdminIssuedToVolunteerAccounts do
  use Ecto.Migration

  # Tokens an admin issued for the command-line worker may lease pages for
  # pipelines that don't run in a browser; self-registered (browser) tokens
  # may not.
  def change do
    alter table(:volunteer_accounts) do
      add :admin_issued, :boolean, null: false, default: false
      add :issued_by, :string
    end
  end
end
