defmodule GlamScribe.Export.Xml do
  @moduledoc """
  Writing XML (and XHTML) as iodata, for the OCR exports
  (`GlamScribe.Export.Alto`, `GlamScribe.Export.Hocr`).
  """

  @doc """
  An element: `attrs` is a list of `{name, value}` (nil values left out),
  `body` iodata, or nil for an empty element (`<name/>`).

      iex> GlamScribe.Export.Xml.element("a", [{"href", "x?a&b"}, {"title", nil}], ["1 < 2"]) |> IO.iodata_to_binary()
      ~s(<a href="x?a&amp;b">1 < 2</a>)
  """
  def element(name, attrs, nil), do: ["<", name, attrs(attrs), "/>"]
  def element(name, attrs, body), do: ["<", name, attrs(attrs), ">", body, "</", name, ">"]

  defp attrs(attrs) do
    for {k, v} <- attrs, v != nil, do: [" ", k, "=\"", escape(to_string(v)), "\""]
  end

  @doc ~S"""
  Escape text for XML content and (double- or single-quoted) attributes,
  dropping characters XML 1.0 can't carry (control characters other than
  tab, newline and carriage return; unpaired surrogates can't occur in
  valid UTF-8). `&apos;` is also an HTML5 character reference, so the
  result is safe in HTML too.

      iex> GlamScribe.Export.Xml.escape(~s(a < b & "c" > 'd'\x00\x0B))
      "a &lt; b &amp; &quot;c&quot; &gt; &apos;d&apos;"
  """
  def escape(s) do
    s
    |> String.replace(
      ~r/[^\x{9}\x{A}\x{D}\x{20}-\x{D7FF}\x{E000}-\x{FFFD}\x{10000}-\x{10FFFF}]/u,
      ""
    )
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end
end
