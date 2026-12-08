defmodule GlamScribeWeb.UIWordsTest do
  @moduledoc "The shared wording helpers: counts, statuses and block labels."
  use ExUnit.Case, async: true

  import GlamScribeWeb.UI

  test "counts get thousands separators and the right plural" do
    assert delimit(0) == "0"
    assert delimit(999) == "999"
    assert delimit(12_345) == "12,345"
    assert delimit(nil) == "0"

    assert plural(1, "item") == "1 item"
    assert plural(0, "item") == "0 items"
    assert plural(12_345, "page") == "12,345 pages"
    assert plural(2, "match", "matches") == "2 matches"
  end

  test "statuses in readers' words; unknown ones pass through" do
    assert status_word("queued") == "Waiting"
    assert status_word("processing") == "Being read"
    assert status_word("done") == "Finished"
    assert status_word("error") == "Couldn't read"
    assert status_word("errors") == "Couldn't read"
    assert status_word("gold") == "gold"
  end

  test "layout labels in readers' words; plain text needs none" do
    assert block_label("paragraph_title") == "Heading"
    assert block_label("page_number") == "Page number"
    assert block_label("number") == "Page number"
    assert block_label("footnote") == "Footnote"
    assert block_label("header") == "Running head"
    assert block_label("footer") == "Footer"
    assert block_label("table") == "Table"
    assert block_label("display_formula") == "Formula"
    assert block_label("caption") == "Caption"
    assert block_label("image") == "Picture"
    assert block_label("text") == nil
    assert block_label(nil) == nil
  end
end
