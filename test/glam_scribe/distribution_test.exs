defmodule GlamScribe.DistributionTest do
  use ExUnit.Case, async: true

  alias GlamScribe.Distribution

  @fly %{
    "FLY_APP_NAME" => "glamscribe",
    "FLY_PRIVATE_IP" => "fdaa:0:1:a7b:1::2",
    "FLY_IMAGE_REF" => "registry.fly.io/glamscribe:deployment-01JABC",
    "SECRET_KEY_BASE" => "secret"
  }

  test "off Fly the node isn't distributed" do
    assert Distribution.config(%{"SECRET_KEY_BASE" => "secret"}) == nil
    assert Distribution.config(Map.delete(@fly, "FLY_PRIVATE_IP")) == nil
    assert Distribution.start(%{}, "/nonexistent", fn _, _ -> flunk("started") end) == :ignore
    # what the application calls: the test run isn't a Fly machine
    assert Distribution.start() == :ignore
  end

  test "a Fly machine is <app>-<image ref suffix>@<private IP>" do
    assert %{node: :"glamscribe-01JABC@fdaa:0:1:a7b:1::2", ip: "fdaa:0:1:a7b:1::2"} =
             Distribution.config(@fly)
  end

  test "the cookie is secret, per image, and RELEASE_COOKIE overrides it" do
    %{cookie: cookie} = Distribution.config(@fly)
    refute Atom.to_string(cookie) =~ "secret"
    assert Distribution.config(@fly).cookie == cookie

    other_image = Map.put(@fly, "FLY_IMAGE_REF", "registry.fly.io/glamscribe:deployment-01JXYZ")
    assert Distribution.config(other_image).cookie != cookie
    assert Distribution.config(Map.put(@fly, "SECRET_KEY_BASE", "other")).cookie != cookie

    assert Distribution.config(Map.put(@fly, "RELEASE_COOKIE", "chosen")).cookie == :chosen
  end

  @tag :tmp_dir
  test "start names the node, sets the cookie and writes the console's arguments", %{
    tmp_dir: dir
  } do
    test = self()
    # the test VM's own cookie, so setting it changes nothing for other tests
    env = Map.put(@fly, "RELEASE_COOKIE", Atom.to_string(:erlang.get_cookie()))

    assert :ok =
             Distribution.start(env, dir, fn name, opts ->
               send(test, {:started, name, opts})
               {:ok, self()}
             end)

    assert_received {:started, :"glamscribe-01JABC@fdaa:0:1:a7b:1::2", %{name_domain: :longnames}}

    path = Path.join(dir, "remsh.args")
    assert File.read!(path) == Distribution.remsh_args(Distribution.config(env))
    # only the app's user (and root, for `fly ssh console`) reads the cookie
    assert Bitwise.band(File.stat!(path).mode, 0o077) == 0
  end

  test "the console is a hidden, non-listening node that attaches IEx" do
    args = Distribution.remsh_args(Distribution.config(@fly))
    %{cookie: cookie} = Distribution.config(@fly)

    assert args =~ "-setcookie #{cookie} "
    assert args =~ " -hidden -name console@fdaa:0:1:a7b:1::2 -dist_listen false "

    assert String.ends_with?(
             args,
             "-extra --no-halt +iex --remsh glamscribe-01JABC@fdaa:0:1:a7b:1::2\n"
           )
  end
end
