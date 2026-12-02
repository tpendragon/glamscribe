defmodule GlamScribe.HtmlTextTest do
  use ExUnit.Case, async: true

  import GlamScribe.HtmlText, only: [to_text: 1]

  test "plain text passes through" do
    assert to_text("just text") == "just text"
    assert to_text("") == ""
  end

  test "<del> content is removed, including multi-line and attributes" do
    assert to_text("keep <del>gone</del>this") == "keep this"
    assert to_text("a<DEL class=\"x\">one\ntwo</DEL>b") == "ab"
    assert to_text("<del>x</del> mid <del>y</del>") == "mid"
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

  test "unknown tags are stripped and trailing spaces trimmed" do
    assert to_text("<span>a</span> <em>b</em>   \n<p>c</p>") == "a b\nc"
  end
end
