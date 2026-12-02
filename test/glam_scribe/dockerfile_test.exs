defmodule GlamScribe.DockerfileTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @dockerfile File.read!(Path.join(@root, "Dockerfile"))
  @dockerignore File.read!(Path.join(@root, ".dockerignore"))

  # the files a stage-less `COPY a b dest/` line copies, by destination
  defp copies do
    for [args] <- Regex.scan(~r/^COPY (?!--)(.+)$/m, @dockerfile, capture: :all_but_first) do
      parts = String.split(args)
      {List.last(parts), Enum.drop(parts, -1)}
    end
  end

  test "the image carries the page models' label files, where the coordinator reads them" do
    # RouterModel.spec/0 and ScriptModel's contract decode volunteers'
    # classifications with these; release paths are under priv/data
    labels = ~w(router/model/labels.json router/model/script_labels.json)
    assert {"priv/data/router/model/", labels} in copies()
    for f <- labels, do: assert(@dockerignore =~ "\n!#{f}\n", "#{f} is dockerignored")

    assert GlamScribe.RouterModel.spec()["outputs"]
  end

  test "the published eval results ship in the image; the run history doesn't" do
    assert @dockerignore =~ "\n!evals/published/\n"
    refute @dockerignore =~ "!evals/runs"
  end

  test "no page-model weights in the image: volunteers fetch them from the Hub" do
    refute @dockerfile =~ "fetch_models"
    refute @dockerfile =~ ~r/\bAS models\b/
    refute @dockerignore =~ "weights.json"
  end
end
