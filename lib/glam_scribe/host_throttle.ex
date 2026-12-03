defmodule GlamScribe.HostThrottle do
  @moduledoc """
  Politeness for manifest fetches (`GlamScribe.IIIF.fetch_document/2`): at
  most one request start per host per interval (default 1 s), across every
  node, since the schedule is a row per host in Postgres. Manifests are
  expensive for institutions to generate; Digital Collections' search pages
  (`GlamScribe.DigitalCollections`) don't come through here.

  A caller reserves the host's next slot (one atomic upsert) and sleeps until
  it, so concurrent callers queue up a second apart instead of racing.

      config :glam_scribe, GlamScribe.HostThrottle,
        interval_ms: 1000,
        # per-host overrides, e.g. an institution that asks for slower
        hosts: %{"figgy.princeton.edu" => 1000}
  """

  alias GlamScribe.Repo

  @doc "The interval for `host`, in ms (0: unthrottled)."
  def interval_ms(host) do
    config = Application.get_env(:glam_scribe, __MODULE__, [])
    Map.get(config[:hosts] || %{}, host, config[:interval_ms] || 1000)
  end

  @doc """
  Reserve `host`'s next request slot; returns how many ms to wait for it.
  """
  def reserve(host, interval_ms \\ nil) do
    case interval_ms || interval_ms(host) do
      0 ->
        0

      ms ->
        %{rows: [[wait]]} =
          Repo.query!(
            """
            INSERT INTO host_throttle AS t (host, next_at)
            VALUES ($1, clock_timestamp() + $2 * interval '1 millisecond')
            ON CONFLICT (host) DO UPDATE
              SET next_at = GREATEST(t.next_at, clock_timestamp()) + $2 * interval '1 millisecond'
            RETURNING GREATEST(0, CEIL(EXTRACT(EPOCH FROM
              (t.next_at - $2 * interval '1 millisecond' - clock_timestamp())) * 1000))::bigint
            """,
            [host, ms]
          )

        wait
    end
  end

  @doc "Wait for a slot to request `url` (its host's)."
  def wait(url) do
    case URI.parse(url).host do
      nil -> :ok
      host -> host |> reserve() |> Process.sleep()
    end
  end
end
