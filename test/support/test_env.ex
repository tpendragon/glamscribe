defmodule GlamScribe.TestEnv do
  @moduledoc """
  App env for one test, restored (or deleted) when it exits. App env is
  global: a module that changes env the code under test reads at call time
  must be `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Put `app`'s `key` for this test; the previous value (or its absence) comes back on exit."
  def put_env(app \\ :glam_scribe, key, value) do
    prev = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(app, key, v)
        :error -> Application.delete_env(app, key)
      end
    end)

    :ok
  end

  @doc "Delete `app`'s `key` for this test; restored on exit."
  def delete_env(app \\ :glam_scribe, key) do
    prev = Application.fetch_env(app, key)
    Application.delete_env(app, key)
    on_exit(fn -> with {:ok, v} <- prev, do: Application.put_env(app, key, v) end)
    :ok
  end
end
