defmodule OcrRunnerWeb.Plugs.WorkerAuth do
  @moduledoc """
  Bearer-token auth for volunteer workers; assigns `:worker` (the name)
  and `:worker_cli?` (whether the token may lease non-browser pipelines'
  pages: admin-issued or operator-configured, see
  `OcrRunner.Volunteer.authenticate/1`).
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, %{name: worker, cli?: cli?}} <-
           OcrRunner.Volunteer.authenticate(String.trim(token)) do
      conn |> assign(:worker, worker) |> assign(:worker_cli?, cli?)
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, ~s({"error":"unauthorized"}))
        |> halt()
    end
  end
end
