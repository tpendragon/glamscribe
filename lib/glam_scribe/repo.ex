defmodule GlamScribe.Repo do
  use Ecto.Repo,
    otp_app: :glam_scribe,
    adapter: Ecto.Adapters.Postgres
end
