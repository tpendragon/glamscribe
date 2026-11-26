defmodule Mix.Tasks.Ocr.Report do
  @shortdoc "Print pipeline × category cer_w matrix (latest run per pipeline+layout config)"
  use Mix.Task
  import Ecto.Query

  @impl true
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [metric: :string, runs: :string])
    Mix.Task.run("app.config")
    Logger.configure(level: :info)
    {:ok, _} = Application.ensure_all_started([:ecto_sql, :ecto_sqlite3])
    {:ok, _} = OcrRunner.Repo.start_link()
    metric = opts[:metric] || "cer_w"

    runs =
      OcrRunner.Repo.all(from r in OcrRunner.Evals.Run, where: r.status == "done", order_by: r.id)
      |> then(fn rs ->
        case opts[:runs] do
          nil -> rs
          ids -> Enum.filter(rs, &(to_string(&1.id) in String.split(ids, ",")))
        end
      end)
      |> Enum.group_by(fn r -> {r.pipeline, Map.get(r.config, "layout", true)} end)
      |> Enum.map(fn {_, rs} -> List.last(rs) end)
      |> Enum.sort_by(& &1.id)

    cats =
      runs
      |> Enum.flat_map(&Map.keys(&1.summary["by_category"] || %{}))
      |> Enum.uniq()
      |> Enum.sort()

    short = fn c -> c |> String.replace("_print", "") |> String.slice(0, 12) end

    header =
      String.pad_trailing("pipeline (run)", 30) <>
        Enum.map_join(cats, "", &String.pad_leading(short.(&1), 13)) <>
        String.pad_leading("s/page", 9)

    Mix.shell().info(header)

    for r <- runs do
      name =
        "#{r.pipeline}#{if Map.get(r.config, "layout", true) == false, do: " [page]", else: ""} (#{r.id})"

      cells =
        Enum.map_join(cats, "", fn c ->
          v = get_in(r.summary, ["by_category", c, metric])

          String.pad_leading(
            if(is_number(v), do: :erlang.float_to_binary(v / 1, decimals: 3), else: "-"),
            13
          )
        end)

      spp = get_in(r.summary, ["overall", "sec_per_page"])
      Mix.shell().info(String.pad_trailing(name, 30) <> cells <> String.pad_leading("#{spp}", 9))
    end
  end
end
