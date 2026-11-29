defmodule OcrRunnerWeb.PipelineVisibility do
  @moduledoc """
  What the public sees of pipeline names. Pipelines that don't run in a
  browser (`OcrRunner.Models.browser_pipelines/0`) are read by the
  admin-run command-line worker; the public sees a neutral label instead
  of their names. Admins see everything.
  """

  alias OcrRunner.Accounts.Scope

  @neutral "a model that can't run in a browser yet"

  @doc "The neutral wording used in place of a non-browser pipeline's name."
  def neutral, do: @neutral

  @doc """
  Whether `pipeline` (a name, optionally `volunteer:`-prefixed) may be
  named to the public: a browser pipeline, `auto`/`auto-accurate`, `none`,
  or nothing at all.
  """
  def public?(nil), do: true
  def public?("volunteer:" <> pipeline), do: public?(pipeline)

  def public?(pipeline) when is_binary(pipeline),
    do: pipeline in ["auto", "auto-accurate", "none"] or browser?(pipeline)

  @doc """
  Whether `pipeline` runs in a browser (today's browser pipelines, or an
  older `browser-` one that earlier readings name).
  """
  def browser?("volunteer:" <> pipeline), do: browser?(pipeline)

  def browser?(pipeline),
    do:
      String.starts_with?(pipeline, "browser-") or
        pipeline in OcrRunner.Models.browser_pipelines()

  @doc """
  `pipeline` for `scope`: unchanged for admins and public pipelines,
  otherwise the neutral label ("other model"). `nil` stays `nil`.
  """
  def label(pipeline, scope) do
    if Scope.admin?(scope) or public?(pipeline), do: pipeline, else: "other model"
  end
end
