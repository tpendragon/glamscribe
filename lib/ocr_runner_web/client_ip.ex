defmodule OcrRunnerWeb.ClientIP do
  @moduledoc """
  The client's IP address as a string, for per-client limits.

  Behind a proxy every request comes from the proxy, so the address is read
  from the header the proxy sets (`config :ocr_runner, :client_ip_header`;
  in prod `CLIENT_IP_HEADER`, default `fly-client-ip`, which Fly's edge
  overwrites, so clients can't spoof it). Without a configured header, or
  when it is missing or malformed, `conn.remote_ip` is used. Only configure
  a header your proxy always sets: otherwise clients choose their own
  address.
  """

  @doc ~S"""
      iex> conn = %Plug.Conn{remote_ip: {10, 0, 0, 1}}
      iex> OcrRunnerWeb.ClientIP.get(conn, nil)
      "10.0.0.1"
      iex> conn = %{conn | req_headers: [{"fly-client-ip", "203.0.113.9"}]}
      iex> OcrRunnerWeb.ClientIP.get(conn, "fly-client-ip")
      "203.0.113.9"
      iex> OcrRunnerWeb.ClientIP.get(%{conn | req_headers: [{"fly-client-ip", "junk"}]}, "fly-client-ip")
      "10.0.0.1"
      iex> OcrRunnerWeb.ClientIP.get(%Plug.Conn{remote_ip: nil}, "")
      "unknown"
  """
  def get(%Plug.Conn{} = conn, header \\ Application.get_env(:ocr_runner, :client_ip_header)) do
    from_header(conn, header) || ntoa(conn.remote_ip)
  end

  defp from_header(_conn, h) when h in [nil, ""], do: nil

  defp from_header(conn, header) do
    with [value | _] <- Plug.Conn.get_req_header(conn, String.downcase(header)),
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
