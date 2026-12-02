defmodule GlamScribe.Accounts do
  @moduledoc """
  Who may administer the site. There are no user accounts: admins sign in
  with Google, and an email is an admin when Google says it's verified and
  it's in `ADMIN_EMAILS` (comma-separated, case-insensitive; config
  `:glam_scribe, :admin_emails`).
  """

  alias GlamScribe.Accounts.Scope

  @doc "The configured admin emails, trimmed and lowercased."
  def admin_emails do
    :glam_scribe
    |> Application.get_env(:admin_emails, [])
    |> Enum.map(&normalize/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc "Whether `email` is one of the admin emails (case-insensitive)."
  def admin_email?(email) when is_binary(email), do: normalize(email) in admin_emails()
  def admin_email?(_), do: false

  @doc """
  Decide a Google sign-in from its userinfo (`email`, `email_verified`):
  `{:ok, email}` for a verified admin email, otherwise
  `{:error, :unverified | :not_admin}`.
  """
  def admit(email, verified) do
    cond do
      not is_binary(email) or verified not in [true, "true"] -> {:error, :unverified}
      admin_email?(email) -> {:ok, normalize(email)}
      true -> {:error, :not_admin}
    end
  end

  @doc """
  The scope for a session's email: an admin scope while the email is
  still on the admin list, otherwise anonymous (`%Scope{}`).
  """
  def scope_for(email) when is_binary(email) do
    if admin_email?(email), do: %Scope{email: email, admin?: true}, else: %Scope{}
  end

  def scope_for(_), do: %Scope{}

  defp normalize(email), do: email |> String.trim() |> String.downcase()
end
