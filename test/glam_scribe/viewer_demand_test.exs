defmodule GlamScribe.ViewerDemandTest do
  # the table and the app's config are global
  use GlamScribe.DataCase, async: false

  alias GlamScribe.{Institutions, Repo, ViewerDemand}
  alias GlamScribe.Library.ManifestRequest

  doctest ViewerDemand

  @figgy "https://figgy.princeton.edu/concern/scanned_resources/2b3c4d5e-1111-4c2a-9a3e-5d6f7a8b9c0d/manifest"

  setup do
    ViewerDemand.clear()
    Institutions.ensure_approved("princeton.edu", "test")
    config = Application.get_env(:glam_scribe, ViewerDemand, [])
    on_exit(fn -> Application.put_env(:glam_scribe, ViewerDemand, config) end)
    %{config: config}
  end

  defp put_config(config, kv),
    do: Application.put_env(:glam_scribe, ViewerDemand, Keyword.merge(config, kv))

  test "by default the work runs in a task after the caller returns", %{config: config} do
    put_config(config, async: true)

    assert ViewerDemand.note(@figgy, "https://a.example.edu") == :ok

    for pid <- Task.Supervisor.children(GlamScribe.TaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    end

    assert [%ManifestRequest{url: @figgy}] = Repo.all(ManifestRequest)
  end

  test "a full table starts afresh, so a manifest can be noted again", %{config: config} do
    put_config(config, max_entries: 1)

    ViewerDemand.note(@figgy, "https://a.example.edu")
    other = String.replace(@figgy, "2b3c4d5e", "3c4d5e6f")
    ViewerDemand.note(other, "https://a.example.edu")

    assert length(Repo.all(ManifestRequest)) == 2
    assert :ets.info(ViewerDemand, :size) == 1
  end

  test "a noted manifest is noted again once its time is up", %{config: config} do
    put_config(config, ttl_ms: 0)

    ViewerDemand.note(@figgy, "https://a.example.edu")
    ViewerDemand.note(@figgy, "https://a.example.edu")

    # the second got as far as the database, which found the first
    assert [_] = Repo.all(ManifestRequest)
  end

  test "a request the checks refuse is dropped quietly" do
    assert ViewerDemand.note("https://localhost/manifest", "https://a.example.edu") == :ok
    assert Repo.all(ManifestRequest) == []
  end
end
