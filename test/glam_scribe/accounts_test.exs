defmodule GlamScribe.AccountsTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Accounts
  alias GlamScribe.Accounts.Scope

  # config/test.exs: ["admin@example.com", "Second.Admin@Example.com"]

  test "admin emails are trimmed and lowercased" do
    assert Accounts.admin_emails() == ["admin@example.com", "second.admin@example.com"]
  end

  test "admin_email? is case-insensitive" do
    assert Accounts.admin_email?("ADMIN@example.com")
    assert Accounts.admin_email?(" second.admin@EXAMPLE.com ")
    refute Accounts.admin_email?("someone@example.com")
    refute Accounts.admin_email?(nil)
  end

  test "admit needs a verified email on the list" do
    assert Accounts.admit("Admin@Example.com", true) == {:ok, "admin@example.com"}
    assert Accounts.admit("admin@example.com", "true") == {:ok, "admin@example.com"}
    assert Accounts.admit("admin@example.com", false) == {:error, :unverified}
    assert Accounts.admit("admin@example.com", nil) == {:error, :unverified}
    assert Accounts.admit(nil, true) == {:error, :unverified}
    assert Accounts.admit("someone@example.com", true) == {:error, :not_admin}
  end

  test "scope_for gives admins an admin scope and everyone else an anonymous one" do
    assert Accounts.scope_for("admin@example.com") ==
             %Scope{email: "admin@example.com", admin?: true}

    # an email taken off the list stops being an admin at once
    assert Accounts.scope_for("former@example.com") == %Scope{}
    assert Accounts.scope_for(nil) == %Scope{}
  end

  test "Scope.admin? only for admin scopes" do
    assert Scope.admin?(%Scope{email: "a@b.c", admin?: true})
    refute Scope.admin?(%Scope{})
    refute Scope.admin?(nil)
  end
end
