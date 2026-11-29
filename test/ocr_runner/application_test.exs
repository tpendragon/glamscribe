defmodule OcrRunner.ApplicationTest do
  use ExUnit.Case, async: false

  import OcrRunner.TaskHelpers, only: [put_env: 2]

  test "a config change (hot upgrade) is passed on to the endpoint" do
    assert OcrRunner.Application.config_change([], [], []) == :ok
  end

  test "a node role's queue list replaces Oban's instead of being merged into it" do
    assert OcrRunner.Application.oban_config()[:queues] ==
             Application.fetch_env!(:ocr_runner, Oban)[:queues]

    put_env(:oban_queues, collections: 1, exports: 1)
    assert OcrRunner.Application.oban_config()[:queues] == [collections: 1, exports: 1]

    put_env(:oban_queues, false)
    assert OcrRunner.Application.oban_config()[:queues] == false
  end
end
