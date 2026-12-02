defmodule GlamScribe.Repo.Migrations.VolunteerHardening do
  use Ecto.Migration

  def change do
    # an admin can suspend a volunteer: their token stops authenticating
    alter table(:volunteer_accounts) do
      add :suspended_at, :utc_datetime
      add :suspended_by, :string
    end

    # an untrusted router's "no text on this page" decision waits here until
    # a second router (or a trusted one) agrees; see Volunteer.submit_route/4
    alter table(:pages) do
      add :route_proposal, :map
    end
  end
end
