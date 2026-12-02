defmodule GlamScribe.TaskHelpers do
  @moduledoc """
  Helpers for testing Mix tasks and Oban workers: app env that is restored
  on exit, a one-model stub pipeline ("t-page") answered over `GlamScribe.HTTPStub`,
  a throwaway eval set, and Mix shell output capture. Modules using these
  must run with `async: false` (they change global app env).
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias GlamScribe.Evals.{Result, Run}
  alias GlamScribe.Repo

  defdelegate put_env(key, value), to: GlamScribe.TestEnv

  @doc "Route Mix.shell output to this process (Mix.shell is global: `async: false`)."
  def capture_shell do
    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
  end

  @doc "Everything the task printed so far, as {:info | :error, message}."
  def shell_output do
    receive do
      {:mix_shell, kind, [msg]} -> [{kind, msg} | shell_output()]
    after
      0 -> []
    end
  end

  @doc "The printed messages joined, for substring assertions."
  def shell_text, do: shell_output() |> Enum.map_join("\n", &elem(&1, 1))

  @doc "A one-tier page pipeline \"t-page\" served by an OpenAI-style stub."
  def t_page_pipeline do
    put_env(:models, %{
      "t-page" => %{
        name: "t-page",
        backend: :openai,
        url: "http://ocr.invalid",
        model: "t-page",
        mode: :page,
        prompt: "OCR",
        logprobs: false
      }
    })

    put_env(:pipelines, %{"t-page" => ["t-page"]})
  end

  @doc """
  Stub the image and chat endpoints and the layout detector: `reply` is the transcription,
  or `:error` for a failing model. Other requests go to `fallback`.
  """
  def stub_ocr(reply, fallback \\ fn conn -> Plug.Conn.send_resp(conn, 599, "unstubbed") end) do
    GlamScribe.FakeLayout.put(
      GlamScribe.FakeLayout.result([%{bbox: [10, 10, 200, 100], label: "text"}])
    )

    GlamScribe.HTTPStub.stub(fn conn ->
      cond do
        String.ends_with?(conn.request_path, "/default.jpg") ->
          Plug.Conn.send_resp(conn, 200, "JPEG")

        conn.request_path == "/v1/chat/completions" and reply == :error ->
          conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"detail" => "failed"})

        conn.request_path == "/v1/chat/completions" ->
          Req.Test.json(conn, %{
            "choices" => [%{"message" => %{"content" => reply}, "finish_reason" => "stop"}],
            "usage" => %{"completion_tokens" => 5}
          })

        true ->
          fallback.(conn)
      end
    end)
  end

  @doc """
  A temporary eval set (`:eval_dir`) with `pages`: maps with at least `:id`
  and `:category`, plus optional `:gt` (ground truth), `:table` (rows) and
  `:diplomatic`. Returns the directory.
  """
  def eval_set(pages) do
    dir = Path.join(System.tmp_dir!(), "ocr_evals_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ground_truth"))

    meta =
      for p <- pages do
        if gt = p[:gt], do: File.write!(Path.join([dir, "ground_truth", p.id <> ".md"]), gt)

        if t = p[:table],
          do:
            File.write!(Path.join([dir, "ground_truth", p.id <> ".table.json"]), Jason.encode!(t))

        if d = p[:diplomatic],
          do: File.write!(Path.join([dir, "ground_truth", p.id <> ".diplomatic.md"]), d)

        %{
          id: p.id,
          category: p.category,
          canvas_label: "c1",
          image_service: "https://iiif.invalid/iiif/2/#{p.id}",
          width: 1000,
          height: 2000
        }
      end

    File.write!(Path.join(dir, "pages.json"), Jason.encode!(meta))
    put_env(:eval_dir, dir)
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  @doc "Insert a finished eval run (attrs override) with results `[{page_key, category, cer, output}]`."
  def eval_run!(attrs, results \\ []) do
    run =
      Repo.insert!(
        struct(
          Run,
          Map.merge(%{pipeline: "t-page", status: "done", config: %{}, summary: %{}}, attrs)
        )
      )

    for {key, cat, cer, output} <- results do
      Repo.insert!(%Result{
        eval_run_id: run.id,
        page_key: key,
        category: cat,
        cer: cer,
        wer: cer,
        bow_f1: 1.0,
        elapsed_ms: 10,
        output: output,
        stats: %{"ref_chars" => 100}
      })
    end

    run
  end
end
