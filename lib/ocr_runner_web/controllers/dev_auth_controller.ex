defmodule OcrRunnerWeb.DevAuthController do
  @moduledoc """
  Local admin sign-in for development, so the admin pages work without a
  Google OAuth client. `GET /dev/sign-in` signs you in as the first address
  on the admin list (`ADMIN_EMAILS`; `admin@localhost` in dev unless set,
  see `config/runtime.exs`).

  Two locks keep it out of production: the route is compiled only when
  `config :ocr_runner, dev_admin_login: true` (set in `config/dev.exs`
  alone), and the action checks the same setting again at runtime. It never
  takes an email from the request.
  """
  use OcrRunnerWeb, :controller

  alias OcrRunner.Accounts
  alias OcrRunnerWeb.UserAuth

  def sign_in(conn, _params) do
    with true <- Application.get_env(:ocr_runner, :dev_admin_login, false) == true,
         [email | _] <- Accounts.admin_emails() do
      conn
      |> UserAuth.log_in_admin(email)
      |> put_flash(:info, "Signed in as #{email} (local dev sign-in).")
      |> redirect(to: ~p"/admin")
    else
      false ->
        conn |> put_status(:not_found) |> text("not found")

      [] ->
        conn
        |> put_flash(:error, "No admin emails are configured (ADMIN_EMAILS).")
        |> redirect(to: ~p"/")
    end
  end
end
