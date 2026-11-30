defmodule OcrRunner.DockerfileTest do
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # the Dockerfile stage `name`, up to the next FROM
  defp stage(name) do
    @root
    |> Path.join("Dockerfile")
    |> File.read!()
    |> String.split(~r/^FROM /m)
    |> Enum.find(&(&1 =~ ~r/\bAS #{name}\s/))
  end

  # lib/ files a stage COPYs: `COPY a b dest/` copies a and b
  defp copied_lib_files(stage) do
    for [args] <- Regex.scan(~r/^COPY (lib\/.+)$/m, stage, capture: :all_but_first),
        file <- args |> String.split() |> Enum.drop(-1),
        do: file
  end

  # OcrRunner modules a source file calls, ignoring docs and comments
  defp referenced_modules(file) do
    code =
      @root
      |> Path.join(file)
      |> File.read!()
      |> String.replace(~r/@(module)?doc\s+"""\n.*?"""/s, "")
      |> String.replace(~r/#.*$/m, "")

    Regex.scan(~r/\bOcrRunner(?:\.[A-Z]\w*)+/, code)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp source_file(module) do
    Module.concat([module]).module_info(:compile)[:source]
    |> to_string()
    |> Path.relative_to(@root)
  end

  test "the models stage copies every module the weight downloader calls" do
    copied = copied_lib_files(stage("models"))
    assert "lib/ocr_runner/weights.ex" in copied
    assert "lib/mix/tasks/ocr.fetch_models.ex" in copied

    for file <- copied, mod <- referenced_modules(file) do
      assert source_file(mod) in copied,
             "#{file} calls #{mod}, but the Dockerfile's models stage doesn't copy #{source_file(mod)}"
    end
  end
end
