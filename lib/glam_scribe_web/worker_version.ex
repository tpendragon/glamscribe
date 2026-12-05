defmodule GlamScribeWeb.WorkerVersion do
  @moduledoc """
  The version of the volunteer worker's code: a hash of the files the site
  serves it from (`GlamScribeWeb.Endpoint.browser_worker_files/0`), sent on
  every volunteer API response as `x-worker-version`
  (`GlamScribeWeb.Plugs.WorkerVersion`).

  A volunteer's browser keeps the worker it loaded for as long as the tab
  stays open; after a deploy that changes the worker, it would go on reading
  pages the old way (a route's new read options ignored, say). The worker
  notes the version it first sees, and when the site reports another, it
  finishes the page in hand and restarts itself, which loads the new code.

  Computed once per boot (the files don't change under a running release).
  """

  @doc "The current version (12 hex digits), or nil when no worker files are found."
  def current do
    case :persistent_term.get(__MODULE__, :unset) do
      :unset ->
        v = compute()
        :persistent_term.put(__MODULE__, v)
        v

      v ->
        v
    end
  end

  @doc """
  The version of the worker files in `dir`: their names and contents,
  hashed; nil if none of them are there.
  """
  def compute(dir \\ GlamScribe.Paths.path("browser_worker")) do
    files =
      for name <- GlamScribeWeb.Endpoint.browser_worker_files(),
          {:ok, body} <- [File.read(Path.join(dir, name))],
          do: [name, 0, body, 0]

    if files != [] do
      :crypto.hash(:sha256, files) |> Base.encode16(case: :lower) |> binary_part(0, 12)
    end
  end
end
