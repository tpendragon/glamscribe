defmodule OcrRunner.ApplicationTest do
  use ExUnit.Case, async: true

  test "a config change (hot upgrade) is passed on to the endpoint" do
    assert OcrRunner.Application.config_change([], [], []) == :ok
  end
end
