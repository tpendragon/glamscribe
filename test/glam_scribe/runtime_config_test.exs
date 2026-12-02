defmodule GlamScribe.RuntimeConfigTest do
  # Evaluates config/runtime.exs as prod/dev would, with OS env vars set
  # here, so it can't run alongside other tests: not async.
  use ExUnit.Case, async: false

  @runtime Path.expand("../../config/runtime.exs", __DIR__)
  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@localhost/db",
    "SECRET_KEY_BASE" => String.duplicate("k", 64)
  }

  defp with_env(vars, fun) do
    old = Map.new(vars, fn {k, _} -> {k, System.get_env(k)} end)

    try do
      Enum.each(vars, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)

      fun.()
    after
      Enum.each(old, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end
  end

  defp admins(env), do: Config.Reader.read!(@runtime, env: env)[:glam_scribe][:admin_emails]
  defp queues(env), do: Config.Reader.read!(@runtime, env: env)[:glam_scribe][:oban_queues]

  defp origins(env),
    do:
      Config.Reader.read!(@runtime, env: env)[:glam_scribe][GlamScribeWeb.Endpoint][:check_origin]

  test "prod accepts sockets from the host, its www name and the Fly app address" do
    env =
      Map.merge(@prod_env, %{"ADMIN_EMAILS" => "a@example.org", "PHX_HOST" => "glamscribe.com"})

    with_env(Map.put(env, "FLY_APP_NAME", "glamscribe"), fn ->
      assert origins(:prod) == [
               "//glamscribe.com",
               "//www.glamscribe.com",
               "//glamscribe.fly.dev"
             ]
    end)

    with_env(Map.put(env, "FLY_APP_NAME", nil), fn ->
      assert origins(:prod) == ["//glamscribe.com", "//www.glamscribe.com"]
    end)
  end

  test "prod refuses to start without ADMIN_EMAILS (no built-in admin)" do
    for unset <- [nil, "", " , "] do
      with_env(Map.put(@prod_env, "ADMIN_EMAILS", unset), fn ->
        assert_raise RuntimeError, ~r/ADMIN_EMAILS is missing/, fn -> admins(:prod) end
      end)
    end
  end

  test "prod takes the list from ADMIN_EMAILS, trimmed and lowercased" do
    with_env(Map.put(@prod_env, "ADMIN_EMAILS", " Ann@Example.org, bo@example.org ,"), fn ->
      assert admins(:prod) == ["ann@example.org", "bo@example.org"]
    end)
  end

  test "dev falls back to admin@localhost for /dev/sign-in" do
    with_env(%{"ADMIN_EMAILS" => nil}, fn -> assert admins(:dev) == ["admin@localhost"] end)

    with_env(%{"ADMIN_EMAILS" => "me@example.org"}, fn ->
      assert admins(:dev) == ["me@example.org"]
    end)
  end

  test "OCR_ROLE unset: dev and prod both pick queues by whether the node serves the site" do
    env = Map.merge(@prod_env, %{"ADMIN_EMAILS" => "a@example.org", "OCR_ROLE" => nil})
    with_env(env, fn -> for e <- [:dev, :prod], do: assert(queues(e) == :web) end)

    # OCR_ROLE=all keeps config.exs's full list (no override)
    with_env(%{env | "OCR_ROLE" => "all"}, fn -> assert queues(:dev) == nil end)
  end
end
