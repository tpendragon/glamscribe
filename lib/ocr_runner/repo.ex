defmodule OcrRunner.Repo do
  use Ecto.Repo,
    otp_app: :ocr_runner,
    adapter: Ecto.Adapters.Postgres
end
