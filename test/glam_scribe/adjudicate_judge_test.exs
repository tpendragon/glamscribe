defmodule GlamScribe.AdjudicateJudgeTest do
  # `judge/3` against a stubbed IIIF server and Gemini endpoint
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub

  alias GlamScribe.{Adjudicate, HTTPStub}

  @token_key {GlamScribe.Gemini, :token}
  @page %{image_service: "https://iiif.invalid/iiif/2/p", width: 1000, height: 2000}
  @spans [%{id: 1, gt: "October", candidate: "Nov", before: "Miss.", after: "27"}]

  setup do
    ledger = Path.join(System.tmp_dir!(), "adj_ledger_#{System.unique_integer([:positive])}")
    Application.put_env(:glam_scribe, :gemini_ledger, ledger)
    Application.put_env(:glam_scribe, :gemini_budget_usd, 100.0)
    :persistent_term.put(@token_key, {"test-tok", System.monotonic_time(:second)})

    on_exit(fn ->
      :persistent_term.erase(@token_key)
      Application.delete_env(:glam_scribe, :gemini_ledger)
      Application.delete_env(:glam_scribe, :gemini_budget_usd)
      File.rm(ledger)
    end)

    :ok
  end

  defp stub(text, opts \\ []) do
    test_pid = self()

    HTTPStub.stub(fn conn ->
      if String.ends_with?(conn.request_path, "/default.jpg") do
        send(test_pid, {:image, conn.request_path})
        Plug.Conn.send_resp(conn, opts[:image_status] || 200, "JPEG")
      else
        {body, conn} = HTTPStub.json_body(conn)
        send(test_pid, {:gemini, conn.request_path, body})

        Req.Test.json(conn, %{
          "candidates" => [%{"content" => %{"parts" => [%{"text" => text}]}}],
          "usageMetadata" => %{"promptTokenCount" => 100, "candidatesTokenCount" => 10}
        })
      end
    end)
  end

  test "sends the full page (at most 3000 px) with the disputes and returns the rulings" do
    rulings = [%{"id" => 1, "verdict" => "GT_RIGHT", "reason" => "clear"}]
    stub("```json\n" <> Jason.encode!(%{"rulings" => rulings}) <> "\n```")

    assert {:ok, ^rulings, usd} = Adjudicate.judge(@page, @spans, [])
    assert usd > 0
    assert_received {:image, "/iiif/2/p/0,0,1000,2000/full/0/default.jpg"}
    assert_received {:gemini, path, body}
    assert path =~ "gemini-4-neon:generateContent"
    assert body["generationConfig"]["thinkingConfig"] == %{"thinkingLevel" => "LOW"}
    assert List.last(hd(body["contents"])["parts"])["text"] =~ ~s([A: "October" | B: "Nov"])
  end

  test "JSON without rulings is unexpected" do
    stub(~s({"verdicts": []}))
    assert {:error, {:unexpected, %{"verdicts" => []}}} = Adjudicate.judge(@page, @spans, [])
  end

  test "errors pass through" do
    stub("not json")
    assert {:error, %Jason.DecodeError{}} = Adjudicate.judge(@page, @spans, model: "m")

    stub("", image_status: 404)
    assert {:error, {:http, 404, _}} = Adjudicate.judge(%{@page | width: 999}, @spans, [])
  end
end
