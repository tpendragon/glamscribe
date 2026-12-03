defmodule GlamScribe.Repo.Migrations.CreateHostThrottle do
  use Ecto.Migration

  # GlamScribe.HostThrottle: when each host may next be sent a manifest
  # request, shared by every node
  def change do
    create table(:host_throttle, primary_key: false) do
      add :host, :text, primary_key: true
      add :next_at, :utc_datetime_usec, null: false
    end
  end
end
