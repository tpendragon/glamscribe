defmodule Mix.Tasks.OcrArgsTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Ocr.{Eval, Ingest}

  describe "ocr.eval parse_args/1" do
    test "accepts documented flags" do
      {opts, "glm"} =
        Eval.parse_args(
          ~w(glm --only en,ru --no-layout --notes hi --enqueue --priority 3 --concurrency 2)
        )

      assert opts[:only] == "en,ru"
      assert opts[:layout] == false
      assert opts[:enqueue]
      assert opts[:priority] == 3
      assert opts[:concurrency] == 2
    end

    test "rejects unknown flags instead of silently ignoring them" do
      assert_raise Mix.Error, ~r/unknown or invalid/, fn ->
        Eval.parse_args(~w(glm --priorty 3))
      end
    end

    test "rejects bad integer values" do
      assert_raise Mix.Error, fn -> Eval.parse_args(~w(glm --priority high)) end
    end

    test "requires exactly one pipeline" do
      assert_raise Mix.Error, ~r/exactly one/, fn -> Eval.parse_args([]) end
      assert_raise Mix.Error, ~r/exactly one/, fn -> Eval.parse_args(~w(glm qwen)) end
    end
  end

  describe "ocr.ingest parse_args/1" do
    test "parses pipeline and page spec" do
      {opts, ["abc", "def"]} = Ingest.parse_args(~w(abc def --pipeline glm --pages 0-2,5))
      assert opts[:pipeline] == "glm"
      assert opts[:pages] == [0, 1, 2, 5]
    end

    test "pages default to nil" do
      {opts, ["abc"]} = Ingest.parse_args(["abc"])
      assert opts[:pages] == nil
    end

    test "rejects unknown flags and missing inputs" do
      assert_raise Mix.Error, fn -> Ingest.parse_args(~w(abc --pipline glm)) end
      assert_raise Mix.Error, ~r/usage/, fn -> Ingest.parse_args([]) end
    end
  end
end
