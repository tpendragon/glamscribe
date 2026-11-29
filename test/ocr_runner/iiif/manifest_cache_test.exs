defmodule OcrRunner.IIIF.ManifestCacheTest do
  use ExUnit.Case, async: false

  alias OcrRunner.IIIF.ManifestCache

  setup do
    ManifestCache.clear()
    prev = Application.get_env(:ocr_runner, :manifest_cache_ttl_ms)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ocr_runner, :manifest_cache_ttl_ms, prev),
        else: Application.delete_env(:ocr_runner, :manifest_cache_ttl_ms)
    end)

    {:ok, counter} = Agent.start_link(fn -> 0 end)
    %{counter: counter}
  end

  defp counting(counter, result) do
    fn _url ->
      Agent.update(counter, &(&1 + 1))
      result
    end
  end

  defp calls(counter), do: Agent.get(counter, & &1)

  test "fresh entries are served from the cache", %{counter: c} do
    fetch = counting(c, {:ok, %{"v" => 1}})
    assert {:ok, %{"v" => 1}} = ManifestCache.fetch("u1", fetch)
    assert {:ok, %{"v" => 1}} = ManifestCache.fetch("u1", fetch)
    assert calls(c) == 1
  end

  test "expired entries are refetched", %{counter: c} do
    Application.put_env(:ocr_runner, :manifest_cache_ttl_ms, 0)
    assert {:ok, _} = ManifestCache.fetch("u2", counting(c, {:ok, %{"v" => 1}}))
    assert {:ok, %{"v" => 2}} = ManifestCache.fetch("u2", counting(c, {:ok, %{"v" => 2}}))
    assert calls(c) == 2
  end

  test "a failed refresh serves the stale copy; failures aren't cached", %{counter: c} do
    assert {:error, {:http, 500}} = ManifestCache.fetch("u3", counting(c, {:error, {:http, 500}}))
    assert {:error, :not_a_manifest} = ManifestCache.fetch("u3", counting(c, {:ok, "html"}))
    assert calls(c) == 2

    assert {:ok, %{"v" => 1}} = ManifestCache.fetch("u3", fn _ -> {:ok, %{"v" => 1}} end)
    Application.put_env(:ocr_runner, :manifest_cache_ttl_ms, 0)
    assert {:ok, %{"v" => 1}} = ManifestCache.fetch("u3", fn _ -> {:error, :timeout} end)
    assert {:ok, %{"v" => 1}} = ManifestCache.fetch("u3", fn _ -> {:ok, [1]} end)
  end
end
