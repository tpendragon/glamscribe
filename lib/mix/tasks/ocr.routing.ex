defmodule Mix.Tasks.Ocr.Routing do
  @shortdoc "Review and approve the eval-driven routing table"
  @moduledoc """
  The eval-driven routing table (`GlamScribe.RoutingPolicy`), from the command line:

      mix ocr.routing                      # show proposals that differ from the approved table
      mix ocr.routing approve CELL [CELL]  # approve those cells' proposals
      mix ocr.routing approve --all        # approve every proposed change
      mix ocr.routing export [PATH]        # write the choices in force to the baseline file

  Approvals are rows in the database (in force at once, with history); the
  checked-in `priv/routing/approved.json` is the baseline, which `export`
  rewrites (default path) so approvals can be reviewed and committed. The
  same review is on `/evals/routing`.
  """
  use Mix.Task
  alias GlamScribe.RoutingPolicy

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case OptionParser.parse(args, strict: [all: :boolean, by: :string]) do
      {opts, ["approve" | cells], _} ->
        target = if opts[:all], do: :all, else: cells
        if target == [], do: Mix.raise("name the cells to approve, or --all")
        ids = RoutingPolicy.approve(target, opts[:by] || System.get_env("USER", "cli"))

        Mix.shell().info(
          if ids == [], do: "nothing to approve", else: "approved: #{Enum.join(ids, ", ")}"
        )

      {_, ["export" | rest], _} ->
        path = List.first(rest) || Path.join(File.cwd!(), "priv/routing/approved.json")
        :ok = RoutingPolicy.export(path)
        Mix.shell().info("wrote #{path}")

      {_, [], _} ->
        for p <- RoutingPolicy.propose(), p.changed? do
          Mix.shell().info(
            "#{p.cell.id} (#{p.pages} pages): #{show(p.approved)}  ->  #{show(p.proposed)}" <>
              if(p.flags == [], do: "", else: "   [#{Enum.join(p.flags, "; ")}]")
          )
        end
    end
  end

  defp show(c),
    do:
      "accurate #{c["accurate"]}#{read(c["accurate_read"])}, volunteers #{c["volunteer"]}#{read(c["read"])}"

  defp read(nil), do: ""
  defp read(r), do: " " <> inspect(r)
end
