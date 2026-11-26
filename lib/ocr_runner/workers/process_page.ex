defmodule OcrRunner.Workers.ProcessPage do
  use Oban.Worker, queue: :pages, max_attempts: 3

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"page_id" => id, "pipeline" => pipeline}}) do
    case OcrRunner.Library.process_page(id, pipeline) do
      :ok -> :ok
      {:error, e} -> {:error, inspect(e)}
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(30)
end
