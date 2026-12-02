defmodule Mix.Tasks.Ocr.RefreshManifest do
  @shortdoc "Re-fetch stored source manifests: mix ocr.refresh_manifest ITEM_ID... | --missing"
  @moduledoc """
  Re-fetches items' source IIIF manifests from Figgy into `item_manifests`
  (`GlamScribe.IIIF.ManifestStore.refresh/1`: a conditional GET, so an
  unchanged manifest costs a 304).

      mix ocr.refresh_manifest 0b6a2f0e-1111-4c2a-9a3e-5d6f7a8b9c0d
      mix ocr.refresh_manifest --missing     # every item without a stored manifest

  `--missing` fetches one manifest at a time with a pause between
  (`--delay-ms`, default 250).
  """
  use Mix.Task

  import Ecto.Query

  alias GlamScribe.IIIF.{ItemManifest, ManifestStore}
  alias GlamScribe.Library.Item
  alias GlamScribe.Repo

  @switches [missing: :boolean, delay_ms: :integer]

  @impl Mix.Task
  def run(args) do
    {opts, ids} =
      case OptionParser.parse(args, strict: @switches) do
        {opts, ids, []} when ids != [] or opts != [] -> {opts, ids}
        _ -> Mix.raise("usage: mix ocr.refresh_manifest ITEM_ID... | --missing [--delay-ms 250]")
      end

    Mix.Ocr.Boot.start()
    delay = Keyword.get(opts, :delay_ms, 250)

    items =
      if opts[:missing] do
        Repo.all(
          from i in Item,
            left_join: m in ItemManifest,
            on: m.item_id == i.id,
            where: is_nil(m.item_id) and i.status != "gold",
            order_by: i.id
        )
      else
        Enum.map(ids, &(Repo.get(Item, &1) || Mix.raise("no item #{&1}")))
      end

    items
    |> Enum.with_index()
    |> Enum.each(fn {item, i} ->
      if i > 0 and delay > 0, do: Process.sleep(delay)
      Mix.shell().info("#{item.id}: #{inspect(ManifestStore.refresh(item))}")
    end)
  end
end
