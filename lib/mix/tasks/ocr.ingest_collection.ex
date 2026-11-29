defmodule Mix.Tasks.Ocr.IngestCollection do
  @shortdoc "Queue a digital-collections collection for OCR: mix ocr.ingest_collection URL_OR_SLUG [--enqueue] [--preview]"
  @moduledoc """
  Ingests every item of a collection on digital-collections.princeton.edu
  and offers their pages to volunteers, like `mix ocr.ingest` per item.

      mix ocr.ingest_collection https://digital-collections.princeton.edu/collections/ethiopic_manuscripts
      mix ocr.ingest_collection ethiopic_manuscripts --preview

  By default the collection is processed right here, in this process (items
  already in the library are skipped, so an interrupted run can just be
  started again). `--enqueue` instead inserts an
  `OcrRunner.Workers.IngestCollection` job for a node running the
  `:collections` queue (`OCR_ROLE=worker` or `all`). `--preview` only
  prints the collection's title and item count.
  """
  use Mix.Task

  alias OcrRunner.{Collections, DigitalCollections}
  alias OcrRunner.Library.Collection

  @switches [enqueue: :boolean, preview: :boolean]

  @doc "Parse CLI args (pure). Raises Mix.Error on unknown flags or a missing/extra input."
  def parse_args(args) do
    case OptionParser.parse(args, strict: @switches) do
      {_opts, _inputs, [_ | _] = invalid} ->
        Mix.raise("unknown or invalid option(s): #{inspect(invalid)}")

      {opts, [input], []} ->
        {opts, input}

      _ ->
        Mix.raise("usage: mix ocr.ingest_collection URL_OR_SLUG [--enqueue] [--preview]")
    end
  end

  @impl true
  def run(args) do
    {opts, input} = parse_args(args)
    start()

    cond do
      opts[:preview] -> preview(input)
      opts[:enqueue] -> enqueue(input)
      true -> ingest(input)
    end
  end

  defp preview(input) do
    case DigitalCollections.preview(input) do
      {:ok, p} -> Mix.shell().info("#{p.title} (#{p.slug}): #{p.item_count} items")
      {:error, e} -> fail(input, e)
    end
  end

  defp enqueue(input) do
    case Collections.queue(input) do
      {:ok, c} ->
        Mix.shell().info(
          "queued collection #{c.slug} \"#{c.title}\" (#{c.item_count} items) for the :collections queue"
        )

      {:error, e} ->
        fail(input, e)
    end
  end

  defp ingest(input) do
    with {:ok, resolved} <- DigitalCollections.resolve(input),
         {:ok, c} <- Collections.record(resolved) do
      Mix.shell().info("ingesting #{c.slug} \"#{c.title}\" (#{c.item_count} items)")
      loop(c)
    else
      {:error, e} -> fail(input, e)
    end
  end

  defp loop(c) do
    case Collections.run(c) do
      {:more, c} ->
        progress(c)
        loop(c)

      {:done, c} ->
        progress(c)
        Mix.shell().info("done: #{c.slug}")

      {:error, reason, c} ->
        progress(c)
        fail(c.slug, reason)
    end
  end

  defp progress(%Collection{} = c) do
    Mix.shell().info(
      "  #{Collection.processed(c)}/#{c.item_count}: #{c.ingested_count} new, " <>
        "#{c.skipped_count} already present, #{c.failed_count} failed"
    )
  end

  defp fail(input, e) do
    Mix.shell().error("failed #{input}: #{Collections.error_message(e)}")
    exit({:shutdown, 1})
  end

  # Repo, PubSub and Oban (without queues), as in `mix ocr.ingest`; already
  # running ones (the app under test) are reused.
  defp start do
    Mix.Task.run("app.config")

    {:ok, _} =
      Application.ensure_all_started([:ecto_sql, :postgrex, :req, :phoenix_pubsub, :oban])

    ok(OcrRunner.Repo.start_link())
    ok(Phoenix.PubSub.Supervisor.start_link(name: OcrRunner.PubSub))

    ok(
      Oban.start_link(
        Keyword.merge(Application.fetch_env!(:ocr_runner, Oban), queues: false, plugins: false)
      )
    )
  end

  defp ok({:ok, _}), do: :ok
  defp ok({:error, {:already_started, _}}), do: :ok
end
