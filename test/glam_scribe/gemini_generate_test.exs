defmodule GlamScribe.GeminiGenerateTest do
  # generateContent over a Req.Test stub, with a fake `gcloud` on PATH for auth
  use ExUnit.Case, async: false
  use GlamScribe.HTTPStub
  alias GlamScribe.{Gemini, HTTPStub}

  @token_key {GlamScribe.Gemini, :token}

  setup do
    dir = Path.join(System.tmp_dir!(), "gemini_gen_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    ledger = Path.join(dir, "ledger.jsonl")
    Application.put_env(:glam_scribe, :gemini_ledger, ledger)
    Application.put_env(:glam_scribe, :gemini_budget_usd, 100.0)
    prev_path = System.get_env("PATH")

    on_exit(fn ->
      System.put_env("PATH", prev_path)
      :persistent_term.erase(@token_key)
      Application.delete_env(:glam_scribe, :gemini_ledger)
      Application.delete_env(:glam_scribe, :gemini_budget_usd)
      File.rm_rf(dir)
    end)

    %{dir: dir, ledger: ledger}
  end

  # a `gcloud` that prints `out` and exits with `status`
  defp fake_gcloud(dir, out, status) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)
    script = Path.join(bin, "gcloud")
    File.write!(script, "#!/bin/sh\necho '#{out}'\nexit #{status}\n")
    File.chmod!(script, 0o755)
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
  end

  defp cache_token(tok, age_s \\ 0),
    do: :persistent_term.put(@token_key, {tok, System.monotonic_time(:second) - age_s})

  defp ok_body(parts, finish \\ "STOP") do
    %{
      "candidates" => [%{"content" => %{"parts" => parts}, "finishReason" => finish}],
      "usageMetadata" => %{"promptTokenCount" => 1000, "candidatesTokenCount" => 10}
    }
  end

  test "posts the page with generation options and records spend", %{ledger: ledger} do
    cache_token("cached-tok")
    test_pid = self()

    HTTPStub.stub(fn conn ->
      {body, conn} = HTTPStub.json_body(conn)
      auth = Plug.Conn.get_req_header(conn, "authorization")
      send(test_pid, {:req, conn.request_path, auth, body})

      Req.Test.json(
        conn,
        ok_body([%{"text" => "thinking", "thought" => true}, %{"text" => "Hello"}, %{}])
      )
    end)

    assert {:ok, %{text: "Hello", tokens: 10, truncated: false, usd: usd}} =
             Gemini.generate("jpeg", "read it",
               model: "gemini-test",
               media_resolution: :high,
               thinking_budget: 128,
               response_schema: %{type: "object"},
               prices: %{input: 1.0, output: 1.0}
             )

    assert_in_delta usd, 0.00101, 1.0e-9
    assert_receive {:req, path, ["Bearer cached-tok"], body}
    assert path =~ "/publishers/google/models/gemini-test:generateContent"
    [%{"parts" => [img, %{"text" => "read it"}]}] = body["contents"]
    assert img["mediaResolution"] == %{"level" => "MEDIA_RESOLUTION_HIGH"}
    gc = body["generationConfig"]
    assert gc["thinkingConfig"] == %{"thinkingBudget" => 128}
    assert gc["responseMimeType"] == "application/json"
    assert gc["maxOutputTokens"] == 8192

    assert [%{"model" => "gemini-test", "input" => 1000}] =
             ledger
             |> File.read!()
             |> String.split("\n", trim: true)
             |> Enum.map(&Jason.decode!/1)
  end

  test "a response with no candidates is an empty transcription" do
    cache_token("tok")
    HTTPStub.stub(&Req.Test.json(&1, %{}))

    assert {:ok, %{text: "", tokens: nil, truncated: false}} =
             Gemini.generate("i", "p", model: "m")
  end

  test "output spent entirely on thinking is an error, not an empty page" do
    cache_token("tok")

    HTTPStub.stub(
      &Req.Test.json(&1, ok_body([%{"text" => "hmm", "thought" => true}], "MAX_TOKENS"))
    )

    assert {:error, :max_tokens_no_output} = Gemini.generate("i", "p", model: "m")
  end

  test "non-200 responses are errors" do
    cache_token("tok")
    HTTPStub.stub(&(&1 |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => "bad"})))
    assert {:error, {:http, 400, %{"error" => "bad"}}} = Gemini.generate("i", "p", model: "m")
  end

  test "a 401 refreshes the token via gcloud and retries once", %{dir: dir} do
    cache_token("stale")
    fake_gcloud(dir, "fresh-tok", 0)

    HTTPStub.stub(fn conn ->
      case Plug.Conn.get_req_header(conn, "authorization") do
        ["Bearer fresh-tok"] -> Req.Test.json(conn, ok_body([%{"text" => "ok"}]))
        _ -> Plug.Conn.send_resp(conn, 401, "expired")
      end
    end)

    assert {:ok, %{text: "ok"}} = Gemini.generate("i", "p", model: "m")
    assert {"fresh-tok", _} = :persistent_term.get(@token_key)
  end

  test "an old cached token is replaced before calling", %{dir: dir} do
    cache_token("old", 11 * 60)
    fake_gcloud(dir, "new-tok", 0)
    test_pid = self()

    HTTPStub.stub(fn conn ->
      send(test_pid, {:auth, Plug.Conn.get_req_header(conn, "authorization")})
      Req.Test.json(conn, ok_body([%{"text" => "ok"}]))
    end)

    assert {:ok, _} = Gemini.generate("i", "p", model: "m")
    assert_receive {:auth, ["Bearer new-tok"]}
  end

  test "a failing gcloud login is reported without calling the API", %{dir: dir} do
    :persistent_term.erase(@token_key)
    fake_gcloud(dir, "ERROR: not logged in", 1)

    assert {:error, {:gcloud_auth, msg}} = Gemini.generate("i", "p", model: "m")
    assert msg =~ "not logged in"
  end

  test "the budget can come from GEMINI_BUDGET_USD" do
    Application.delete_env(:glam_scribe, :gemini_budget_usd)
    prev = System.get_env("GEMINI_BUDGET_USD")
    System.put_env("GEMINI_BUDGET_USD", "2.5")

    on_exit(fn ->
      if prev,
        do: System.put_env("GEMINI_BUDGET_USD", prev),
        else: System.delete_env("GEMINI_BUDGET_USD")
    end)

    assert Gemini.budget_usd() == 2.5
  end
end
