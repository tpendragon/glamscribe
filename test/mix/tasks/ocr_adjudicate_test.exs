defmodule Mix.Tasks.Ocr.AdjudicateTest do
  # global Req stub, Gemini ledger/budget env and token cache
  use GlamScribe.DataCase, async: false
  use GlamScribe.HTTPStub

  import GlamScribe.TaskHelpers
  alias Mix.Tasks.Ocr.Adjudicate

  @moduletag :capture_log

  describe "parse_args/1" do
    test "requires --run and rejects anything else" do
      assert Adjudicate.parse_args(~w(--run 3 --judge j --only en --max-spans 5)) ==
               [run: 3, judge: "j", only: "en", max_spans: 5]

      assert_raise Mix.Error, ~r/--run RUN_ID is required/, fn -> Adjudicate.parse_args([]) end
      assert_raise Mix.Error, ~r/unknown or invalid/, fn -> Adjudicate.parse_args(~w(--rn 3)) end

      assert_raise Mix.Error, ~r/unexpected arguments/, fn ->
        Adjudicate.parse_args(~w(--run 3 x))
      end
    end
  end

  describe "run/1" do
    setup do
      capture_shell()

      dir =
        eval_set([
          %{id: "en_a", category: "en_print", gt: "on same terms named within"},
          %{id: "en_b", category: "en_print", gt: "identical text"},
          %{id: "ru_c", category: "ru_print", gt: "один два"}
        ])

      ledger = Path.join(dir, "ledger.jsonl")
      put_env(:gemini_ledger, ledger)
      put_env(:gemini_budget_usd, 5.0)

      # a cached (fake) access token, so no gcloud call is made
      :persistent_term.put({GlamScribe.Gemini, :token}, {"test", System.monotonic_time(:second)})
      on_exit(fn -> :persistent_term.erase({GlamScribe.Gemini, :token}) end)

      run =
        eval_run!(%{}, [
          {"en_a", "en_print", 0.3, "on the same terms named herein"},
          {"en_b", "en_print", 0.0, "identical text"},
          {"ru_c", "ru_print", 0.5, "один три"}
        ])

      %{dir: dir, run: run}
    end

    test "asks the judge about each disputed span and writes its rulings", %{dir: dir, run: run} do
      test_pid = self()

      stub_ocr("unused", fn conn ->
        send(test_pid, {:judge, conn.host, conn.request_path})

        Req.Test.json(conn, %{
          "candidates" => [
            %{
              "content" => %{
                "parts" => [
                  %{"text" => Jason.encode!(%{"rulings" => [%{"id" => 1, "ruling" => "B"}]})}
                ]
              },
              "finishReason" => "STOP"
            }
          ],
          "usageMetadata" => %{"promptTokenCount" => 1000, "candidatesTokenCount" => 100}
        })
      end)

      Adjudicate.run(~w(--run #{run.id} --judge test-judge --only en))

      # only en_a has disputes; ru_c is filtered out by --only
      assert_received {:judge, "aiplatform.googleapis.com", path}
      assert path =~ "models/test-judge:generateContent"
      refute_received {:judge, _, _}

      out = shell_text()
      assert out =~ "en_a: 2 disputes"
      assert out =~ "TOTAL by {kind, ruling}"
      assert out =~ "Gemini spend so far: $0.004"

      written =
        Path.join([dir, "adjudication_test-judge", "en_a.json"])
        |> File.read!()
        |> Jason.decode!()

      assert written["run"] == run.id
      assert Enum.map(written["disputes"], & &1["ruling"]) == ["B", "MISSING"]
    end

    test "judge failures are reported per page and don't stop the run", %{run: run} do
      # the page image can't be fetched (the default stub answers 599)
      Adjudicate.run(~w(--run #{run.id} --max-spans 1))

      out = shell_output()
      assert [{:error, "en_a: {:http, 599, " <> _}, {:error, "ru_c: " <> _} | _] = out
      assert {:info, "\nTOTAL by {kind, ruling}: %{}"} in out
    end
  end
end
