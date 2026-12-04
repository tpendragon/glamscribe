defmodule GlamScribe.PageData do
  @moduledoc """
  Best-effort cleanup of stored page data (`regions`, `stats`) at display
  and export time, with the same rules that validate new volunteer
  submissions (`GlamScribe.Volunteer.Region`, `GlamScribe.Volunteer.Provenance`):

    * a region without a well-formed `bbox` and short `label` is dropped;
      a field with the wrong type is dropped (and an over-long `text`
      truncated), keeping the rest of the region;
    * a stats key the provenance allowlist knows, with the wrong type, is
      dropped; on volunteer pages (`pipeline` "volunteer:…") unknown keys
      are dropped too, as they came from an untrusted worker.

  Used by pages that render stored rows and for stored contributions.
  """

  alias GlamScribe.Volunteer.{Embedded, Provenance, Region, Submission}

  @doc "Regions that can be rendered, exported and aggregated safely (at most 500)."
  def sanitize_regions(regions) when is_list(regions) do
    regions
    |> Enum.flat_map(fn r ->
      case sanitize_region(r) do
        {:ok, r} -> [r]
        :drop -> []
      end
    end)
    |> Enum.take(Submission.max_regions())
  end

  def sanitize_regions(_), do: []

  @doc """
  One region: `{:ok, region}` or `:drop`. A region that passes as it is
  comes back unchanged.
  """
  def sanitize_region(%{} = r) do
    r = Embedded.stringify(r)

    case changeset_fields(Region.changeset(%Region{}, r)) do
      # valid: keep it as stored, with values Ecto coerced (e.g. "2" -> 2)
      # normalised; attempts are typed already and kept as they are
      {:ok, struct} ->
        {:ok, Map.merge(r, struct |> Embedded.to_map() |> Map.delete("attempts"))}

      {:error, _} ->
        repair_region(truncate_text(r))
    end
  end

  def sanitize_region(_), do: :drop

  defp repair_region(r) do
    case changeset_fields(Region.changeset(%Region{}, r)) do
      {:ok, struct} ->
        {:ok, Embedded.to_map(struct)}

      {:error, bad} ->
        if Enum.any?(bad, &(&1 in [:bbox, :label])) do
          :drop
        else
          # every error is on a field we drop, so this passes
          {:ok, struct} =
            changeset_fields(
              Region.changeset(%Region{}, Map.drop(r, Enum.map(bad, &to_string/1)))
            )

          {:ok, Embedded.to_map(struct)}
        end
    end
  end

  defp truncate_text(%{"text" => t} = r) when is_binary(t),
    do: %{r | "text" => String.slice(t, 0, Region.max_text())}

  defp truncate_text(r), do: r

  # valid struct, or the fields with errors (an invalid embed counts as its field)
  defp changeset_fields(cs) do
    if cs.valid? do
      {:ok, Ecto.Changeset.apply_changes(cs)}
    else
      embeds =
        for {field, changes} <- cs.changes,
            is_list(changes),
            Enum.any?(changes, &match?(%Ecto.Changeset{valid?: false}, &1)),
            do: field

      {:error, Keyword.keys(cs.errors) ++ embeds}
    end
  end

  # what accept/3 adds to a volunteer page's stats besides the provenance
  @volunteer_keys ~w(worker contributions route)

  @doc """
  Stats that can be rendered safely. `pipeline` decides whether unknown keys
  are kept (our own pipeline's) or dropped (a volunteer's).
  """
  def sanitize_stats(%{} = stats, pipeline) do
    stats = Embedded.stringify(stats)
    known = Map.take(stats, Provenance.keys())

    prov = Provenance.changeset(%Provenance{}, known)

    clean? =
      prov.valid? and
        Enum.all?(Map.take(stats, @volunteer_keys), &own_stat?/1) and
        (not volunteer?(pipeline) or
           Enum.all?(Map.keys(stats), &(&1 in Provenance.keys() or &1 in @volunteer_keys)))

    if clean?,
      do: Map.merge(stats, prov |> Ecto.Changeset.apply_changes() |> Embedded.to_map()),
      else: rebuild_stats(stats, known, pipeline)
  end

  def sanitize_stats(_, _), do: %{}

  defp own_stat?({_, nil}), do: true
  defp own_stat?({"worker", v}), do: is_binary(v)
  defp own_stat?({"contributions", v}), do: is_integer(v)
  defp own_stat?({"route", v}), do: is_map(v)

  defp rebuild_stats(stats, known, pipeline) do
    typed = typed_provenance(known)

    own =
      stats
      |> Map.take(@volunteer_keys)
      |> Enum.filter(&own_stat?/1)
      |> Map.new()

    base =
      if volunteer?(pipeline),
        do: own,
        else: Map.drop(stats, Provenance.keys() ++ @volunteer_keys) |> Map.merge(own)

    Map.merge(base, typed)
  end

  @doc "Provenance a worker sent, cleaned the same way (for stored contributions)."
  def sanitize_provenance(%{} = prov), do: typed_provenance(Embedded.stringify(prov))
  def sanitize_provenance(_), do: %{}

  defp typed_provenance(params) do
    case changeset_fields(Provenance.changeset(%Provenance{}, params)) do
      {:ok, struct} ->
        Embedded.to_map(struct)

      {:error, bad} ->
        # every error is on a field we drop, so this passes
        params = Map.drop(params, Enum.map(bad, &to_string/1))
        {:ok, struct} = changeset_fields(Provenance.changeset(%Provenance{}, params))
        Embedded.to_map(struct)
    end
  end

  defp volunteer?("volunteer:" <> _), do: true
  defp volunteer?(_), do: false

  @doc """
  The regions to show and annotate for a reading. A page read region by
  region was read from the layout model's boxes: those. A page read whole
  was read without them (they stay stored, unused): the boxes the reading
  model reported itself (`"source" => "model"`, `GlamScribe.ModelBlocks`),
  or none.

      iex> GlamScribe.PageData.shown_regions([%{"label" => "text"}, %{"label" => "text", "text" => "a", "source" => "model"}])
      [%{"label" => "text", "text" => "a", "source" => "model"}]
      iex> GlamScribe.PageData.shown_regions([%{"label" => "text", "text" => "a"}, %{"label" => "image"}])
      [%{"label" => "text", "text" => "a"}, %{"label" => "image"}]
      iex> GlamScribe.PageData.shown_regions([%{"label" => "page"}, %{"label" => "text"}])
      []
      iex> GlamScribe.PageData.shown_regions(nil)
      []
  """
  def shown_regions(regions) when is_list(regions) do
    regions = Enum.filter(regions, &is_map/1)

    cond do
      (model = Enum.filter(regions, &(&1["source"] == "model"))) != [] -> model
      Enum.any?(regions, &(is_binary(&1["text"]) and &1["text"] != "")) -> regions
      true -> []
    end
  end

  def shown_regions(_), do: []

  @doc "A page with regions and stats safe to render (for LiveViews)."
  def display(nil), do: nil

  def display(%{regions: regions, stats: stats, pipeline: pipeline} = page),
    do: %{page | regions: sanitize_regions(regions), stats: sanitize_stats(stats, pipeline)}
end
