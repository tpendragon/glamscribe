defmodule GlamScribe.DepsFloorTest do
  @moduledoc """
  Renovate's lock maintenance deletes mix.lock and resolves afresh under Hex's
  cooldown, so without a floor it can go back to a release older than the
  locked one (on 2026-12-16 it picked postgrex 0.23.0, retired for a security
  issue, over the locked fix). mix.exs requirements are `~> x.y.z` floors, and
  Renovate raises them with each update.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  defp hex_deps do
    for dep <- Mix.Project.config()[:deps],
        {name, req, _opts} = normalize(dep),
        is_binary(req),
        do: {name, req}
  end

  defp normalize({name, req}) when is_binary(req), do: {name, req, []}
  defp normalize({name, opts}) when is_list(opts), do: {name, nil, opts}
  defp normalize({name, req, opts}), do: {name, req, opts}

  test "every Hex dependency's requirement is a floor at a patch version" do
    for {name, req} <- hex_deps() do
      assert req =~ ~r/^~> \d+\.\d+\.\d+$/,
             "#{name} #{inspect(req)}: use ~> x.y.z so a lock refresh can't go below x.y.z"
    end
  end

  test "the locked version of every Hex dependency meets its floor" do
    lock = Mix.Dep.Lock.read()

    for {name, req} <- hex_deps() do
      assert {:hex, _, version, _, _, _, _, _} = lock[name], "#{name} isn't locked from Hex"
      assert Version.match?(version, req), "#{name} is locked at #{version}, below #{req}"
    end
  end

  test "Renovate raises the floors with each Hex update, security fixes included" do
    config = Path.join(@root, "renovate.json") |> File.read!() |> Jason.decode!()

    assert Enum.any?(
             config["packageRules"],
             &(&1["matchManagers"] == ["mix"] and &1["rangeStrategy"] == "bump")
           )

    assert config["osvVulnerabilityAlerts"]
    assert config["vulnerabilityAlerts"]["rangeStrategy"] == "bump"
  end
end
