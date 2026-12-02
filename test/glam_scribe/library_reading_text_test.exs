defmodule GlamScribe.LibraryReadingTextTest do
  use ExUnit.Case, async: true
  alias GlamScribe.Library
  alias GlamScribe.Library.Page

  test "drops page_number regions and keeps reading order" do
    page = %Page{
      regions: [
        %{"order" => 2, "label" => "page_number", "text" => "16"},
        %{"order" => 1, "label" => "text", "text" => "Second"},
        %{"order" => 0, "label" => "header", "text" => "RUNNING HEAD"}
      ]
    }

    assert Library.reading_text(page) == "RUNNING HEAD\n\nSecond"
  end

  test "page-mode text strips a lone leading/trailing page number line" do
    for n <- ["16", "xii", "— 16 —", "(4)"] do
      page = %Page{regions: [], text: "Body line one\nBody line two\n#{n}"}
      assert Library.reading_text(page) == "Body line one\nBody line two"
    end

    page = %Page{regions: [], text: "7\nChapter text"}
    assert Library.reading_text(page) == "Chapter text"

    # a page that is only a page number reads as empty
    assert Library.reading_text(%Page{regions: [], text: "12"}) == ""
  end

  test "keeps numbers that are part of the text" do
    page = %Page{regions: [], text: "In 1865 the license\nwas granted."}
    assert Library.reading_text(page) == "In 1865 the license\nwas granted."
  end
end
