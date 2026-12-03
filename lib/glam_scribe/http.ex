defmodule GlamScribe.HTTP do
  @moduledoc """
  The one place the app builds its Req requests: `defaults` (the call's own
  options), then the app-wide `config :glam_scribe, :req_options` (tests route
  everything to a `Req.Test` stub there), then `overrides` (options a caller
  was handed, e.g. the volunteer client's `:req_options`).
  """

  @user_agent "GlamScribe (+https://glamscribe.com; collaborative OCR of library collections)"
  @doc "How the app identifies itself to the servers it fetches from."
  def user_agent, do: @user_agent

  def new(defaults \\ [], overrides \\ []) do
    defaults
    |> Req.new()
    |> Req.merge(Application.get_env(:glam_scribe, :req_options, []))
    |> Req.merge(overrides)
  end
end
