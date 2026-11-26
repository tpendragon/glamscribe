defmodule OcrRunnerWeb.Plugs.WorkerAuth do
  @moduledoc "Bearer-token auth for volunteer workers; assigns `:worker`."
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, worker} <- OcrRunner.Volunteer.worker_for_token(String.trim(token)) do
      assign(conn, :worker, worker)
    else
      _ ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, ~s({"error":"unauthorized"}))
        |> halt()
    end
  end
end
