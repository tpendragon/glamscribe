defmodule GlamScribe.PublicAddressTest do
  use ExUnit.Case, async: true

  alias GlamScribe.PublicAddress

  doctest GlamScribe.PublicAddress

  test "public names: real top-level domains only" do
    for host <-
          ~w(figgy.princeton.edu gallica.bnf.fr iiif.bodleian.ox.ac.uk xn--80ak6aa92e.com A.B.ORG) do
      assert PublicAddress.public_name?(host), host
    end

    for host <-
          [
            "",
            "localhost",
            "a.localhost",
            "db.internal",
            "app.flycast",
            "nas.local",
            "x.lan",
            "x.home",
            "x.corp",
            "x.test",
            "x.example",
            "x.invalid",
            "1.0.0.10.in-addr.arpa",
            "x.onion",
            "printer",
            "10.0.0.1",
            "::1",
            "a..b.com",
            "a.b.com.",
            "-a.com",
            "a_b.com",
            "a.b.1com",
            String.duplicate("a.", 127) <> "com",
            nil
          ] do
      refute PublicAddress.public_name?(host), inspect(host)
    end
  end

  test "public IPv4 addresses, not private, shared, loopback, link-local or reserved ones" do
    for ip <- [
          {128, 112, 128, 15},
          {8, 8, 8, 8},
          {100, 63, 0, 1},
          {172, 32, 0, 1},
          {198, 20, 0, 1}
        ] do
      assert PublicAddress.public_ip?(ip), inspect(ip)
    end

    for ip <- [
          {0, 0, 0, 0},
          {10, 9, 8, 7},
          {100, 64, 0, 1},
          {100, 127, 255, 255},
          {127, 0, 0, 1},
          {169, 254, 169, 254},
          {172, 16, 0, 1},
          {172, 31, 255, 255},
          {192, 0, 0, 8},
          {192, 0, 2, 1},
          {192, 168, 0, 1},
          {198, 18, 0, 1},
          {198, 19, 255, 1},
          {198, 51, 100, 7},
          {203, 0, 113, 9},
          {224, 0, 0, 1},
          {255, 255, 255, 255}
        ] do
      refute PublicAddress.public_ip?(ip), inspect(ip)
    end
  end

  test "public IPv6: global unicast, less documentation, Teredo and 6to4; mapped IPv4 as IPv4" do
    assert PublicAddress.public_ip?({0x2606, 0x4700, 0, 0, 0, 0, 0, 0x1111})
    assert PublicAddress.public_ip?({0, 0, 0, 0, 0, 0xFFFF, 0x8070, 0x800F})

    for ip <- [
          {0, 0, 0, 0, 0, 0, 0, 0},
          {0, 0, 0, 0, 0, 0, 0, 1},
          {0xFDAA, 0, 0, 0, 0, 0, 0, 1},
          {0xFC00, 0, 0, 0, 0, 0, 0, 1},
          {0xFE80, 0, 0, 0, 0, 0, 0, 1},
          {0xFF02, 0, 0, 0, 0, 0, 0, 1},
          {0x2001, 0x0DB8, 0, 0, 0, 0, 0, 1},
          {0x2001, 0, 0, 0, 0, 0, 0, 1},
          {0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1},
          {0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001},
          :nope
        ] do
      refute PublicAddress.public_ip?(ip), inspect(ip)
    end
  end

  test "a host is public only if it resolves, and only to public addresses" do
    assert PublicAddress.public_host?("a.org", fn "a.org" -> {:ok, [{8, 8, 8, 8}]} end)
    refute PublicAddress.public_host?("a.org", fn _ -> {:ok, [{8, 8, 8, 8}, {10, 0, 0, 1}]} end)
    refute PublicAddress.public_host?("a.org", fn _ -> {:ok, []} end)
    refute PublicAddress.public_host?("a.org", fn _ -> {:error, :nxdomain} end)
  end

  test "real DNS: localhost is loopback, so it's never public; .invalid doesn't resolve" do
    assert {:ok, addresses} = PublicAddress.resolve("localhost")
    assert Enum.any?(addresses, &(&1 in [{127, 0, 0, 1}, {0, 0, 0, 0, 0, 0, 0, 1}]))
    refute PublicAddress.public_host?("localhost")
    assert PublicAddress.resolve("nothing-here.invalid") == {:error, :nxdomain}
  end
end
