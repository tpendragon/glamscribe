defmodule GlamScribeWeb.Plugs.WorkerAuth do
  @moduledoc """
  Bearer-token auth for volunteer workers; assigns `:worker` (the name)
  and `:worker_cli?` (whether the token may lease non-browser pipelines'
  pages and is trusted with single readings: admin-issued or
  operator-configured, see `GlamScribe.Volunteer.authenticate/1`).

  Unknown tokens get 401; a suspended account's token gets 403.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, %{name: worker, cli?: cli?}} <-
           GlamScribe.Volunteer.authenticate(String.trim(token)) do
      conn |> assign(:worker, worker) |> assign(:worker_cli?, cli?)
    else
      {:error, :suspended} -> refuse(conn, 403, ~s({"error":"suspended"}))
      _ -> refuse(conn, 401, ~s({"error":"unauthorized"}))
    end
  end

  defp refuse(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, body)
    |> halt()
  end
end
