defmodule GlamScribe.HtmlTextFiguresTest do
  use ExUnit.Case, async: true
  alias GlamScribe.HtmlText

  test "removes figure heading, type line and two description paragraphs" do
    t = """
    Real text before.

    ### Figure – Candle with Barbed Wire
    *Type: logo*

    The image is a logo featuring a candle.

    The candle is rectangular with a flame above it.

    Real text after.
    """

    assert HtmlText.strip_figure_descriptions(t) == "Real text before.\n\nReal text after."
  end

  test "keeps text glued before the heading in the same block" do
    t =
      "La salud... un derecho\n### Figure – Logo\n*Type: logo*\n\nDescription.\n\nMore description.\n\nNext text."

    assert HtmlText.strip_figure_descriptions(t) == "La salud... un derecho\n\nNext text."
  end

  test "stops skipping at the next heading" do
    t = "### Figure – Abstract Pattern\n\n## Chapter 2\n\nBody."
    assert HtmlText.strip_figure_descriptions(t) == "## Chapter 2\n\nBody."
  end

  test "text without figures is unchanged" do
    assert HtmlText.strip_figure_descriptions("A\n\nB") == "A\n\nB"
  end

  test "drops LightOnOCR-2 1B image placeholders and 'Note: The image' paragraphs" do
    t =
      "# BASTA\n\nNO VOTA, DECIDE\n\n![image](image_1.png)\n\nNote: The image contains two stylized illustrations of a face."

    assert HtmlText.strip_figure_descriptions(t) == "# BASTA\n\nNO VOTA, DECIDE"
  end

  test "a sentence merely mentioning a note is kept" do
    assert HtmlText.strip_figure_descriptions("Note: the meeting is at 5.") ==
             "Note: the meeting is at 5."
  end
end
