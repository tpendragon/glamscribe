defmodule OcrRunner.RecognizerConfidenceTest do
  use ExUnit.Case, async: true

  alias OcrRunner.Recognizer

  defp tok(t, lp), do: %{"token" => t, "logprob" => lp}

  test "nil and [] give nil" do
    assert Recognizer.confidence(nil) == nil
    assert Recognizer.confidence([]) == nil
  end

  test "integer logprobs don't crash" do
    assert %{mean_logprob: m, low_rate: lr, min_logprob: mn, n: 2} =
             Recognizer.confidence([tok("a", 0), tok("b", -1)])

    assert m == -0.5
    assert lr == 0.5
    assert mn == -1.0
    assert is_float(m) and is_float(mn)
  end

  test "whitespace-only tokens and missing tokens are ignored" do
    c =
      Recognizer.confidence([
        tok("a", -0.1),
        tok(" ", -9.0),
        tok("\n", -9.0),
        %{"logprob" => -9.0}
      ])

    assert c.n == 1
    assert c.mean_logprob == -0.1
  end

  test "non-numeric logprobs are skipped; all-skipped gives nil" do
    assert Recognizer.confidence([tok("a", nil), tok(" ", -1.0)]) == nil
    assert Recognizer.confidence([tok("a", nil), tok("b", -0.2)]).n == 1
  end

  test "low_rate is the share of tokens with p < 0.5" do
    ln_half = :math.log(0.5)
    toks = [tok("a", 0.0), tok("b", -0.1), tok("c", ln_half - 0.01), tok("d", -3.0)]
    assert %{low_rate: 0.5, n: 4} = Recognizer.confidence(toks)

    # exactly p = 0.5 is not "low"
    assert Recognizer.confidence([tok("a", ln_half)]).low_rate == +0.0
  end

  test "rounding" do
    c = Recognizer.confidence([tok("a", -0.123456), tok("b", -0.654321), tok("c", -1.0)])
    assert c.mean_logprob == Float.round((-0.123456 - 0.654321 - 1.0) / 3, 4)
    assert c.low_rate == Float.round(1 / 3, 4)
    assert c.min_logprob == -1.0
  end
end

defmodule OcrRunner.RecognizerHTTPTest do
  # stubs Req globally (see OcrRunner.HTTPStub)
  use ExUnit.Case, async: false
  use OcrRunner.HTTPStub

  alias OcrRunner.{HTTPStub, Recognizer}

  @openai %{
    name: "t",
    backend: :openai,
    url: "http://stub.invalid",
    model: "m",
    prompt: "OCR this"
  }
  @ollama %{name: "t", backend: :ollama, url: "http://stub.invalid", model: "m", prompt: "OCR"}

  describe "openai backend" do
    test "sends image + prompt and parses the response" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        {body, conn} = HTTPStub.json_body(conn)

        send(
          test_pid,
          {:req, conn.request_path, body, Plug.Conn.get_req_header(conn, "authorization")}
        )

        Req.Test.json(conn, %{
          "choices" => [
            %{
              "message" => %{"content" => "hello"},
              "finish_reason" => "stop",
              "logprobs" => %{"content" => [%{"token" => "hello", "logprob" => -0.01}]}
            }
          ],
          "usage" => %{"completion_tokens" => 3}
        })
      end)

      assert {:ok, r} = Recognizer.recognize(Map.put(@openai, :api_key, "sekrit"), "IMG")
      assert %{text: "hello", tokens: 3, truncated: false, confidence: %{n: 1}} = r
      assert is_integer(r.elapsed_ms)

      assert_received {:req, "/v1/chat/completions", body, ["Bearer sekrit"]}
      assert body["model"] == "m"
      assert body["temperature"] == 0
      assert body["max_tokens"] == 4096
      assert body["logprobs"] == true
      [%{"content" => [img, txt]}] = body["messages"]
      assert img["image_url"]["url"] == "data:image/jpeg;base64," <> Base.encode64("IMG")
      assert txt == %{"type" => "text", "text" => "OCR this"}
    end

    test "output that landed in reasoning_content is an error, not an empty page" do
      HTTPStub.stub(fn conn ->
        Req.Test.json(conn, %{
          "choices" => [
            %{
              "message" => %{"content" => "", "reasoning_content" => "<p>text</p>"},
              "finish_reason" => "stop"
            }
          ]
        })
      end)

      assert {:error, :output_in_reasoning} = Recognizer.recognize(@openai, "IMG")
    end

    test "empty prompt sends the image alone; opts override prompt/max_tokens; extra_body merged" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        {body, conn} = HTTPStub.json_body(conn)
        send(test_pid, {:body, body, Plug.Conn.get_req_header(conn, "authorization")})

        Req.Test.json(conn, %{
          "choices" => [%{"message" => %{"content" => nil}, "finish_reason" => "length"}]
        })
      end)

      spec =
        Map.merge(@openai, %{prompt: "", logprobs: false, extra_body: %{repetition_penalty: 1.05}})

      assert {:ok, %{text: "", truncated: true, confidence: nil}} =
               Recognizer.recognize(spec, "I")

      assert_received {:body, body, []}
      assert [%{"content" => [%{"type" => "image_url"}]}] = body["messages"]
      refute Map.has_key?(body, "logprobs")
      assert body["repetition_penalty"] == 1.05

      Recognizer.recognize(@openai, "I", prompt: "Other", max_tokens: 10)
      assert_received {:body, body, _}
      assert body["max_tokens"] == 10
      assert List.last(hd(body["messages"])["content"])["text"] == "Other"
    end

    test "non-200 is an error" do
      HTTPStub.stub(fn conn ->
        conn |> Plug.Conn.put_status(503) |> Req.Test.json(%{"e" => 1})
      end)

      assert {:error, {:http, 503, %{"e" => 1}}} = Recognizer.recognize(@openai, "I")
    end

    test "transport errors are returned" do
      HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               Recognizer.recognize(@openai, "I")
    end
  end

  describe "ollama backend" do
    test "parses /api/chat responses" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        {body, conn} = HTTPStub.json_body(conn)
        send(test_pid, {:req, conn.request_path, body})

        Req.Test.json(conn, %{
          "message" => %{"content" => "text"},
          "eval_count" => 7,
          "done_reason" => "length",
          "logprobs" => [%{"token" => "t", "logprob" => 0}]
        })
      end)

      spec = Map.merge(@ollama, %{options: %{repeat_penalty: 1.1}, num_ctx: 999})

      assert {:ok, %{text: "text", tokens: 7, truncated: true, confidence: %{n: 1}}} =
               Recognizer.recognize(spec, "IMG")

      assert_received {:req, "/api/chat", body}
      assert body["stream"] == false
      assert body["think"] == false

      assert body["options"] == %{
               "temperature" => 0,
               "num_predict" => 4096,
               "num_ctx" => 999,
               "repeat_penalty" => 1.1
             }

      assert [%{"content" => "OCR", "images" => [img]}] = body["messages"]
      assert img == Base.encode64("IMG")
    end

    test "repeat-limit abort is a degenerate, truncated result" do
      HTTPStub.stub(fn conn ->
        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{"error" => "prediction aborted, token repeat limit reached"})
      end)

      assert {:ok, %{text: "", truncated: true, aborted: :repeat_limit}} =
               Recognizer.recognize(@ollama, "I")
    end

    test "other errors" do
      HTTPStub.stub(fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "oom"})
      end)

      assert {:error, {:http, 500, %{"error" => "oom"}}} = Recognizer.recognize(@ollama, "I")
    end

    test "transport errors are returned" do
      HTTPStub.stub(&Req.Test.transport_error(&1, :econnrefused))

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               Recognizer.recognize(@ollama, "I")
    end
  end

  describe "server URLs, concurrency caps and Gemini" do
    setup do
      saved = for k <- [:ollama_url, :openai_url], do: {k, Application.get_env(:ocr_runner, k)}
      Application.put_env(:ocr_runner, :ollama_url, "http://ollama.invalid")
      Application.put_env(:ocr_runner, :openai_url, "http://openai.invalid")

      on_exit(fn ->
        for {k, v} <- saved,
            do:
              if(v,
                do: Application.put_env(:ocr_runner, k, v),
                else: Application.delete_env(:ocr_runner, k)
              )
      end)
    end

    test "specs without a url use the configured server for their backend" do
      test_pid = self()

      HTTPStub.stub(fn conn ->
        send(test_pid, {:host, conn.host})

        Req.Test.json(conn, %{
          "message" => %{"content" => "o"},
          "choices" => [%{"message" => %{"content" => "c"}}]
        })
      end)

      assert {:ok, %{text: "o"}} = Recognizer.recognize(Map.delete(@ollama, :url), "I")
      assert_received {:host, "ollama.invalid"}
      assert {:ok, %{text: "c"}} = Recognizer.recognize(Map.delete(@openai, :url), "I")
      assert_received {:host, "openai.invalid"}
    end

    test "a spec with concurrency runs through the node's limiter" do
      HTTPStub.stub(&Req.Test.json(&1, %{"choices" => [%{"message" => %{"content" => "c"}}]}))
      spec = Map.merge(@openai, %{name: "capped-#{System.unique_integer()}", concurrency: 1})
      assert {:ok, %{text: "c", elapsed_ms: _}} = Recognizer.recognize(spec, "I")
    end

    test "the gemini backend goes through the spend guard" do
      Application.put_env(:ocr_runner, :gemini_budget_usd, 0.0)
      on_exit(fn -> Application.delete_env(:ocr_runner, :gemini_budget_usd) end)

      spec = %{name: "g", backend: :gemini, model: "gemini-x", prompt: "OCR"}
      assert {:error, :budget_exceeded} = Recognizer.recognize(spec, "I")
    end
  end
end
