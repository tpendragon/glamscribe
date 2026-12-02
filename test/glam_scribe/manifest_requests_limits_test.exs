defmodule GlamScribe.ManifestRequestsLimitsTest do
  # app env (the limits)
  use GlamScribe.DataCase, async: false

  import GlamScribe.TestEnv

  alias GlamScribe.{Institutions, ManifestRequests}

  test "a domain nobody has approved takes at most :pending_per_domain waiting requests" do
    put_env(ManifestRequests, pending_per_domain: 2)
    ip = "203.0.113.#{System.unique_integer([:positive])}"
    url = &"https://iiif.capped.edu/#{&1}"

    {:ok, _} = ManifestRequests.create(%{"url" => url.(1)}, ip: ip)
    {:ok, _} = ManifestRequests.create(%{"url" => url.(2)}, ip: ip)

    assert {:error, cs} = ManifestRequests.create(%{"url" => url.(3)}, ip: ip)
    assert %{url: [msg]} = errors_on(cs)
    assert msg =~ "many requests waiting for capped.edu"

    # once approved, requests are fetched right away: no cap
    {:ok, _} = Institutions.approve(Institutions.get_by_domain("capped.edu"), "admin")
    assert {:ok, _} = ManifestRequests.create(%{"url" => url.(3)}, ip: ip)
  end
end
