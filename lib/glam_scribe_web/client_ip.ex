defmodule GlamScribeWeb.ClientIP do
  @moduledoc """
  The client's IP address as a string, for per-client limits.

  Behind a proxy every request comes from the proxy, so the address is read
  from the header the proxy sets (`config :glam_scribe, :client_ip_header`;
  in prod `CLIENT_IP_HEADER`, default `fly-client-ip`, which Fly's edge
  overwrites, so clients can't spoof it). Without a configured header, or
  when it is missing or malformed, `conn.remote_ip` is used. Only configure
  a header your proxy always sets: otherwise clients choose their own
  address.

  LiveViews (`from_socket/2`) only see the websocket's `x-` headers and
  peer address (the endpoint's `connect_info`), so a non-`x-` header like
  `fly-client-ip` is read at page load instead: the `:browser` pipeline
  records the address in the (signed) session (`put_session/2`).
  """

  @doc ~S"""
      iex> conn = %Plug.Conn{remote_ip: {10, 0, 0, 1}}
      iex> GlamScribeWeb.ClientIP.get(conn, nil)
      "10.0.0.1"
      iex> conn = %{conn | req_headers: [{"fly-client-ip", "203.0.113.9"}]}
      iex> GlamScribeWeb.ClientIP.get(conn, "fly-client-ip")
      "203.0.113.9"
      iex> GlamScribeWeb.ClientIP.get(%{conn | req_headers: [{"fly-client-ip", "junk"}]}, "fly-client-ip")
      "10.0.0.1"
      iex> GlamScribeWeb.ClientIP.get(%Plug.Conn{remote_ip: nil}, "")
      "unknown"
  """
  def get(%Plug.Conn{} = conn, header \\ Application.get_env(:glam_scribe, :client_ip_header)) do
    from_headers(conn.req_headers, header) || ntoa(conn.remote_ip)
  end

  @doc """
  Plug for the `:browser` pipeline: keeps the client's address (`get/2`)
  in the session, for LiveViews (`from_socket/2`). Writes the session only
  when the address changed.
  """
  def put_session(conn, _opts) do
    ip = get(conn)

    if Plug.Conn.get_session(conn, "client_ip") == ip,
      do: conn,
      else: Plug.Conn.put_session(conn, "client_ip", ip)
  end

  @doc """
  The client's address in a connected LiveView's `mount/3` (needs
  `connect_info: [:peer_data, :x_headers, ...]` on the socket): the
  configured header if the websocket carries it (`x-` headers only), else
  the address recorded in `session` at page load (`put_session/2`), else
  the websocket's peer address.
  """
  def from_socket(socket, session, header \\ Application.get_env(:glam_scribe, :client_ip_header)) do
    x_headers = Phoenix.LiveView.get_connect_info(socket, :x_headers) || []
    peer = Phoenix.LiveView.get_connect_info(socket, :peer_data) || %{}

    # (the session is signed: the address is the one put_session/2 stored)
    from_headers(x_headers, header) || session["client_ip"] || ntoa(peer[:address])
  end

  defp from_headers(_headers, h) when h in [nil, ""], do: nil

  defp from_headers(headers, header) do
    with {_, value} <- List.keyfind(headers, String.downcase(header), 0),
         first = value |> String.split(",") |> hd() |> String.trim(),
         {:ok, ip} <- :inet.parse_address(String.to_charlist(first)) do
      ntoa(ip)
    else
      _ -> nil
    end
  end

  defp ntoa(nil), do: "unknown"
  defp ntoa(ip), do: ip |> :inet.ntoa() |> to_string()
end
