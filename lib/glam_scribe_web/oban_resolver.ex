defmodule GlamScribeWeb.ObanResolver do
  @moduledoc """
  Oban Web access: full access for admins, none for anyone else (the
  route is also behind `GlamScribeWeb.UserAuth.require_admin/2`).
  """
  @behaviour Oban.Web.Resolver

  alias GlamScribe.Accounts.Scope

  @impl true
  def resolve_user(conn), do: conn.assigns[:current_scope]

  @impl true
  def resolve_access(user) do
    if Scope.admin?(user), do: :all, else: {:forbidden, "/"}
  end
end
