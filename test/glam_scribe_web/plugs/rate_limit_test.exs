defmodule GlamScribeWeb.Plugs.RateLimitTest do
  use ExUnit.Case, async: true

  alias GlamScribeWeb.Plugs.RateLimit

  doctest RateLimit

  test "addresses in one IPv6 /64 share a bucket; anything else is its own" do
    assert RateLimit.bucket("2001:db8::1") == RateLimit.bucket("2001:db8::ffff:2")
    refute RateLimit.bucket("2001:db8::1") == RateLimit.bucket("2001:db8:0:1::1")
    assert RateLimit.bucket("unknown") == "unknown"
    assert RateLimit.bucket(nil) == nil
  end
end
