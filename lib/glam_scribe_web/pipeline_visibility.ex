defmodule GlamScribeWeb.PipelineVisibility do
  @moduledoc """
  What the public sees of pipeline names. Pipelines that don't run in a
  browser (`GlamScribe.Models.browser_pipelines/0`) are read by the
  admin-run command-line worker; the public sees a neutral label instead
  of their names. Admins see everything.
  """

  alias GlamScribe.Accounts.Scope

  @neutral "another model"

  @doc """
  Whether `pipeline` (a name, optionally `volunteer:`-prefixed) may be
  named to the public: a browser pipeline, `auto`, `none`,
  or nothing at all.
  """
  def public?(nil), do: true
  def public?("volunteer:" <> pipeline), do: public?(pipeline)

  def public?(pipeline) when is_binary(pipeline),
    do: pipeline in ["auto", "none"] or browser?(pipeline)

  @doc """
  Whether `pipeline` runs in a browser (today's browser pipelines, or an
  older `browser-` one that earlier readings name).
  """
  def browser?("volunteer:" <> pipeline), do: browser?(pipeline)

  def browser?(pipeline),
    do:
      String.starts_with?(pipeline, "browser-") or
        pipeline in GlamScribe.Models.browser_pipelines()

  @doc """
  `pipeline` for `scope`: unchanged for admins and public pipelines,
  otherwise the neutral label ("another model"). `nil` stays `nil`.
  """
  def label(pipeline, scope) do
    if Scope.admin?(scope) or public?(pipeline), do: pipeline, else: @neutral
  end

  @doc """
  The model's name for people (`GlamScribe.PipelineInfo`'s `name`, without
  the `volunteer:` prefix), or the neutral label where `scope` may not see
  it. `nil` stays `nil`.
  """
  def name(nil, _scope), do: nil

  def name(pipeline, scope) do
    if Scope.admin?(scope) or public?(pipeline),
      do:
        pipeline
        |> String.replace_prefix("volunteer:", "")
        |> GlamScribe.PipelineInfo.get()
        |> Map.fetch!(:name),
      else: @neutral
  end
end
