defmodule GlamScribe.HtmlTextTest do
  use ExUnit.Case, async: true

  import GlamScribe.HtmlText, only: [to_text: 1]

  doctest GlamScribe.HtmlText

  test "plain text passes through" do
    assert to_text("just text") == "just text"
    assert to_text("") == ""
  end

  test "struck-through text is kept, marked ~~ (multi-line, attributes)" do
    assert to_text("keep <del>struck</del> this") == "keep ~~struck~~ this"
    assert to_text("a <DEL class=\"x\">one\ntwo</DEL> b") == "a ~~one\ntwo~~ b"
    assert to_text("<del>x</del> mid <del>y</del>") == "~~x~~ mid ~~y~~"
    assert to_text("<p>Hotel <del> Malherbe </del></p>") == "Hotel ~~Malherbe~~"
  end

  test "typewriter strike-overs are dropped, the words under them kept" do
    assert to_text("a <del>xxx valuable xxx</del> b") == "a ~~valuable~~ b"
    assert to_text("a <del>XXXX</del> b <del>///</del> c <del>===</del> d") == "a  b  c  d"
    # an x that is part of a word stays
    assert to_text("<del>xx-ray box</del>") == "~~xx-ray box~~"
  end

  test "Markdown strikethrough keeps its marks; empty strikes go" do
    assert to_text("at No ~~Direct, in~~ the Landing") == "at No ~~Direct, in~~ the Landing"
    assert to_text("a ~~xxx~~ b") == "a  b"
    # stray tildes aren't strikethrough
    assert to_text("~~~ ~ ~p~ ~~ ~ 2~~~~") == "~~~ ~ ~p~ ~~ ~ 2~~~~"
    assert to_text("approx ~~ 5") == "approx ~~ 5"
  end

  test "images and Image/Figure/Picture/Diagram-labeled divs are removed" do
    assert to_text("a<img src=\"x.png\" alt=\"pic\"/>b") == "ab"

    for label <- ~w(Image Figure Picture Diagram) do
      html =
        ~s(<p>before</p><div class="i" data-label="#{label}">a photo of a cat</div><p>after</p>)

      assert to_text(html) == "before\n\nafter"
    end

    assert to_text(~s(<div data-label="Text">kept</div>)) == "kept"
  end

  test "<br> variants become newlines" do
    assert to_text("a<br>b<br/>c<BR />d") == "a\nb\nc\nd"
  end

  test "block tags become paragraph breaks" do
    assert to_text("<p>one</p><p>two</p>") == "one\n\ntwo"
    assert to_text("<h1>Title</h1><div>body</div>") == "Title\n\nbody"
    assert to_text("<ul><li>a</li><li>b</li></ul>") == "a\n\nb"
    # never more than one blank line
    assert to_text("<div><p>x</p></div><p>y</p>") == "x\n\ny"
  end

  test "math tags are unwrapped" do
    assert to_text("E = <math display=\"inline\">mc^2</math>") == "E = mc^2"
  end

  test "entities are decoded, &amp; last" do
    assert to_text("a&nbsp;b &lt;c&gt; &quot;d&quot; &#39;e&apos;") == "a b <c> \"d\" 'e'"
    assert to_text("AT&amp;T") == "AT&T"
    # &amp;lt; is a literal "&lt;", not "<"
    assert to_text("&amp;lt;") == "&lt;"
  end

  test "tables become pipe-separated rows" do
    html = "<table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table>"
    rows = to_text(html) |> String.split("\n", trim: true)
    assert rows == ["A | B |", "1 | 2 |"]
  end

  test "a row stays on one line when the HTML has a <td> a line, or a break in a cell" do
    # (a ledger page Chandra read with every cell on a line of its own)
    html = """
    <table>
      <thead>
        <tr>
          <th>Dec 25</th>
          <th>New St</th>
        </tr>
      </thead>
      <tr>
        <td>Jan 7</td>
        <td>Time &amp; Tide</td>
        <td>Jan 11 paid 0.50<br>extra paid 5.50
    by to salary</td>
        <td></td>
      </tr>
    </table>
    """

    rows = to_text(html) |> String.split("\n", trim: true)

    assert rows == [
             "Dec 25 | New St |",
             "Jan 7 | Time & Tide | Jan 11 paid 0.50 extra paid 5.50 by to salary |  |"
           ]

    assert GlamScribe.Tables.extract_rows(to_text(html)) == [
             ["Dec 25", "New St"],
             ["Jan 7", "Time & Tide", "Jan 11 paid 0.50 extra paid 5.50 by to salary", ""]
           ]
  end

  test "line breaks outside tables are kept" do
    assert to_text("<p>Dear Sir,<br>\nyours</p><table><tr><td>a</td></tr></table>") ==
             "Dear Sir,\n\nyours\n\na |"
  end

  test "unknown tags are stripped and trailing spaces trimmed" do
    assert to_text("<span>a</span> <em>b</em>   \n<p>c</p>") == "a b\nc"
  end
end
