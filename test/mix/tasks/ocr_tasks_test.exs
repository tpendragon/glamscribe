defmodule Mix.Tasks.OcrTasksTest do
  @moduledoc """
  The tasks parse options inline in `run/1` and immediately start the
  repo/Oban/app, so parsing can't be exercised without side effects.
  These tests pin the documented CLI surface instead.
  """
  use ExUnit.Case, async: true

  test "ocr.eval documents its flags" do
    doc = Mix.Task.shortdoc(Mix.Tasks.Ocr.Eval)
    for flag <- ~w(--only --no-layout --notes), do: assert(doc =~ flag)
  end

  test "ocr.ingest documents its flags" do
    doc = Mix.Task.shortdoc(Mix.Tasks.Ocr.Ingest)
    for flag <- ~w(--pipeline --pages --volunteer), do: assert(doc =~ flag)
  end

  test "ocr.ingest parses --volunteer and --replication" do
    {opts, ["abc"]} =
      Mix.Tasks.Ocr.Ingest.parse_args(~w(abc --volunteer --replication 2 --pages 0-2))

    assert opts[:volunteer] == true
    assert opts[:replication] == 2
    assert opts[:pages] == [0, 1, 2]
  end

  test "ocr.eval with no pipeline argument fails before starting anything" do
    assert_raise Mix.Error, fn -> Mix.Tasks.Ocr.Eval.run(["--no-layout"]) end
  end

  test "ocr.eval with more than one positional argument fails before starting anything" do
    assert_raise Mix.Error, fn -> Mix.Tasks.Ocr.Eval.run(["a", "b"]) end
  end
end
