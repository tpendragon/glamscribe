defmodule GlamScribe.PublicAddress do
  @moduledoc """
  Whether a host is a public website, before we fetch what the public asks us
  to (`GlamScribe.ManifestRequests`): the guard against being pointed at our
  own network (server-side request forgery).

    * its name (`public_name?/1`): a DNS name under a real top-level domain,
      not an IP literal or an internal or special-use name (`localhost`,
      `*.internal` and `*.flycast` on Fly's private network, `*.local`, ...);
    * where it resolves (`public_host?/2`), checked at each fetch: every
      address must be public, so a name that points (or is later pointed) at
      a loopback, private, link-local, shared or reserved address, or Fly's
      private network (`fdaa::/16`, unique-local), is refused.

  An admin still approves each new website before anything is fetched from it
  (`GlamScribe.Institutions`); these keep a mistaken approval harmless.
  """

  import Bitwise

  # internal and special-use top-level names (RFC 6761, 6762, 7686, 8375;
  # Fly's private network; common private-network conventions)
  @internal ~w(localhost local internal flycast lan home corp intranet private test example invalid arpa onion alt)

  # DNS labels, then a top-level name that starts with a letter: no IP
  # literal (v4 or v6), port, trailing dot, or single label
  @name ~r/\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]\z/

  @doc """
  Whether `host` names a public website.

      iex> GlamScribe.PublicAddress.public_name?("iiif.bodleian.ox.ac.uk")
      true
      iex> GlamScribe.PublicAddress.public_name?("glamscribe-db.internal")
      false
      iex> GlamScribe.PublicAddress.public_name?("10.0.0.1")
      false
  """
  def public_name?(host) when is_binary(host) do
    host = String.downcase(host)

    byte_size(host) <= 253 and Regex.match?(@name, host) and
      List.last(String.split(host, ".")) not in @internal
  end

  def public_name?(_), do: false

  @doc """
  Whether `host` resolves, and only to public addresses. `resolve` is
  `resolve/1` unless a test gives its own.
  """
  def public_host?(host, resolve \\ &resolve/1) do
    case resolve.(host) do
      {:ok, [_ | _] = addresses} -> Enum.all?(addresses, &public_ip?/1)
      _ -> false
    end
  end

  @doc "The host's IPv4 and IPv6 addresses (DNS), or `{:error, :nxdomain}`."
  def resolve(host) do
    name = String.to_charlist(host)

    case for(
           family <- [:inet, :inet6],
           {:ok, list} <- [:inet.getaddrs(name, family)],
           ip <- list,
           do: ip
         ) do
      [] -> {:error, :nxdomain}
      addresses -> {:ok, Enum.uniq(addresses)}
    end
  end

  @doc """
  Whether an address (an `:inet` tuple) is a public one. IPv6 must be global
  unicast (`2000::/3`), less documentation, Teredo and 6to4 (which wrap IPv4
  addresses); an IPv4-mapped address is judged as its IPv4 address.

      iex> GlamScribe.PublicAddress.public_ip?({128, 112, 128, 15})
      true
      iex> GlamScribe.PublicAddress.public_ip?({10, 0, 0, 1})
      false
      iex> GlamScribe.PublicAddress.public_ip?({0xFDAA, 0, 0, 0, 0, 0, 0, 1})
      false
  """
  def public_ip?({a, b, c, _d}) do
    not (a == 0 or a == 10 or a == 127 or a >= 224 or
           (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 198 and b in [18, 19]) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  # ::ffff:a.b.c.d
  def public_ip?({0, 0, 0, 0, 0, 0xFFFF, hi, lo}),
    do: public_ip?({hi >>> 8, hi &&& 0xFF, lo >>> 8, lo &&& 0xFF})

  def public_ip?({a, b, _, _, _, _, _, _}) do
    (a &&& 0xE000) == 0x2000 and
      not (a == 0x2001 and b == 0x0DB8) and
      not (a == 0x2001 and b == 0) and
      a != 0x2002
  end

  def public_ip?(_), do: false
end
