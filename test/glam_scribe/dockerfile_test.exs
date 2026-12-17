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

  test "the image builds with the Elixir and OTP that .tool-versions pins" do
    tools =
      Path.join(@root, ".tool-versions")
      |> File.read!()
      |> String.split("\n", trim: true)
      # (a line can end in a comment: Renovate's, on erlang)
      |> Map.new(&(&1 |> String.split("#") |> hd() |> String.split() |> List.to_tuple()))

    assert @dockerfile =~
             "\nARG ELIXIR_VERSION=#{String.replace(tools["elixir"], ~r/-otp-\d+$/, "")}\n"

    assert @dockerfile =~ "\nARG OTP_VERSION=#{tools["erlang"]}\n"
  end

  test "the build stage takes Debian's security updates, not just the base tag's" do
    # Grype flags packages fixed after the base image was cut (issue #1); the
    # libraries copied into the release image come from this stage
    runs = Regex.scan(~r/^RUN apt-get update -y && apt-get upgrade -y/m, @dockerfile)
    assert length(runs) == 1
    assert length(Regex.scan(~r/apt-get install -y/, @dockerfile)) == 1
  end

  test "the release image is distroless, pinned by digest, and runs nothing at build time" do
    assert @dockerfile =~
             ~r"^FROM gcr\.io/distroless/cc-debian13:nonroot@sha256:[0-9a-f]{64} AS runner$"m

    [_, final] = String.split(@dockerfile, "\nFROM runner\n")
    refute final =~ ~r/^RUN /m
    refute final =~ "/bin/sh"

    assert final =~
             ~s|ENTRYPOINT ["/app/erts/bin/erlexec", "-noshell", "+fnu", "-s", "elixir", "start_cli",|

    assert final =~
             ~s|CMD ["-mode", "embedded", "-boot", "/app/releases/current/start", "-extra", "--no-halt"]|

    assert final =~ "PHX_SERVER=true"
  end

  test "the release ships no baked-in cookie and no shell scripts" do
    assert @dockerfile =~ "rm -r releases/COOKIE bin"
    refute File.exists?(Path.join(@root, "rel"))
  end

  test "no page-model weights in the image: volunteers fetch them from the Hub" do
    refute @dockerfile =~ "fetch_models"
    refute @dockerfile =~ ~r/\bAS models\b/
    refute @dockerignore =~ "weights.json"
  end
end
