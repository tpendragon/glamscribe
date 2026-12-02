defmodule GlamScribe.ApplicationTest do
  use ExUnit.Case, async: false

  import GlamScribe.TaskHelpers, only: [put_env: 2]

  test "a config change (hot upgrade) is passed on to the endpoint" do
    assert GlamScribe.Application.config_change([], [], []) == :ok
  end

  test "a node role's queue list replaces Oban's instead of being merged into it" do
    assert GlamScribe.Application.oban_config()[:queues] ==
             Application.fetch_env!(:glam_scribe, Oban)[:queues]

    put_env(:oban_queues, collections: 1, exports: 1)
    assert GlamScribe.Application.oban_config()[:queues] == [collections: 1, exports: 1]

    put_env(:oban_queues, false)
    assert GlamScribe.Application.oban_config()[:queues] == false
  end

  test "OCR_ROLE unset (:web): the light queues on a node serving the site, none elsewhere" do
    put_env(:oban_queues, :web)
    light = GlamScribe.Application.web_queues()

    # mix phx.server / bin/server
    assert GlamScribe.Application.oban_config(true)[:queues] == light
    assert Keyword.keys(light) == [:collections, :requests, :exports]
    # mix run, mix ocr.*: nothing gets picked up and orphaned
    assert GlamScribe.Application.oban_config(false)[:queues] == false
    # the default asks the endpoint (not serving in tests)
    assert GlamScribe.Application.oban_config()[:queues] == false
  end
end
