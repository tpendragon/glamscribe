defmodule GlamScribe.CollectionExports do
  @moduledoc """
  Pre-generated bulk downloads of a collection, or of everything from one
  institution: every finished page of its items as `glam_scribe.page/2`
  JSON Lines, gzipped, served by `GET /collections/:slug/pages.jsonl` and
  `GET /institutions/:domain/pages.jsonl` (and `.jsonl.gz`). An export's
  target is `{:collection, id}` or `{:institution, id}`; functions given a
  bare id mean a collection.

  Why pre-generated: building a collection's records takes many queries,
  and a download can be read as slowly as a client likes. Streaming from
  the database while the client reads would keep a pool connection checked
  out for as long as the slowest reader wanted (a handful of stalled
  downloads would exhaust the pool and take the site down). Generation
  reads the database in short keyset-paginated batches
  (`GlamScribe.Dataset.record_batches/2`), never inside a long transaction,
  and serving touches only the store.

  ## Storage

  Each generation is one gzipped file, kept in `GlamScribe.ExportStore`
  under `collection-<id>-<generation>.jsonl.gz` (or `institution-...`): an
  S3-compatible bucket in production, `dir/0` otherwise. Only the gzipped
  form is kept (about a fifth of the size): a `.jsonl` download is the same
  bytes with `Content-Encoding: gzip` for a client that accepts it, and
  decompressed as it is sent for one that doesn't
  (`GlamScribeWeb.DownloadController`).

  What the current generation is lives on the collection's (or
  institution's) row, in `export` (jsonb): the key, record and item
  counts, a fingerprint of the records' inputs, the generation time, and
  the bytes and SHA-256 of both the gzipped and the uncompressed records
  (the latter for the decompressed response's validators). The row is
  written only once the file is completely stored, so a reader always sees
  a complete generation; the previous generation is kept until the next
  one (a request that read the row a moment ago, or is following a
  redirect, can still fetch it), and the one before is deleted.

  ## When exports are (re)generated

  An `GlamScribe.Workers.ExportCollection` job on the `:exports` queue:

    * `item_changed/1`: from `GlamScribe.Library.refresh_item_status/1`, which
      runs whenever an item's pages change (a page finished, re-offered,
      superseded...): its collections' and its institution's exports. Debounced: a job is scheduled `debounce_s` seconds out
      (default 600) and further changes while it waits join it, so each
      collection is regenerated at most once per window.
    * `request_now/1`: when a collection finishes ingesting, and when an
      export is requested that doesn't exist yet (pulling a waiting
      debounced job forward).

  A job whose collection's records haven't changed since the current export
  (same `GlamScribe.Dataset.records_fingerprint/1`) writes nothing.

  Config (`config :glam_scribe, GlamScribe.CollectionExports`): `:debounce_s`,
  `:batch_size` (records per query, default 500).
  """

  import Ecto.Query

  alias GlamScribe.{Dataset, ExportStore, Institutions, Library, Repo}
  alias GlamScribe.Library.{Collection, CollectionItem, Institution, Item}
  alias GlamScribe.Workers.ExportCollection

  require Logger

  defp config(key, default),
    do: Application.get_env(:glam_scribe, __MODULE__, []) |> Keyword.get(key, default)

  @doc """
  The local directory: where generations are written before they are
  stored, and where `GlamScribe.ExportStore.Local` keeps them.
  """
  def dir do
    Application.get_env(:glam_scribe, :collection_exports_dir) ||
      Path.join(System.tmp_dir!(), "glam_scribe_exports")
  end

  def debounce_s, do: config(:debounce_s, 600)

  defp target(%Collection{id: id}), do: {:collection, id}
  defp target(%Institution{id: id}), do: {:institution, id}
  defp target({kind, _} = t) when kind in [:collection, :institution], do: t
  defp target(id) when is_integer(id), do: {:collection, id}

  defp schema({:collection, _}), do: Collection
  defp schema({:institution, _}), do: Institution

  defp args({:collection, id}), do: %{collection_id: id}
  defp args({:institution, id}), do: %{institution_id: id}

  # ---- reading ------------------------------------------------------------------

  @doc """
  The current export of a collection or institution (or target, or a
  collection's id): `{:ok, export}` or `:none` (never generated, or its
  file is gone, e.g. a fresh local directory).

  A loaded collection or institution is read as loaded (no query); a target
  or id reads its row.

  `export`: `%{records:, items:, generated_at: NaiveDateTime, fingerprint:,
  jsonl: %{bytes:, sha256:}, gz: %{key:, bytes:, sha256:}}` (`jsonl`: the
  records uncompressed, which are not stored).
  """
  def current(%Collection{export: e}), do: from_row(e)
  def current(%Institution{export: e}), do: from_row(e)
  def current(target), do: target |> target() |> row_export() |> from_row()

  defp row_export({_, id} = t),
    do: Repo.one(from x in schema(t), where: x.id == ^id, select: x.export)

  defp from_row(%{"jsonl" => j, "gz" => %{"key" => key} = g, "generated_at" => at} = m)
       when is_binary(key) do
    with {:ok, at} <- NaiveDateTime.from_iso8601(at),
         true <- ExportStore.available?(key) do
      {:ok,
       %{
         records: m["records"],
         items: m["items"],
         fingerprint: m["fingerprint"],
         generated_at: at,
         jsonl: %{bytes: j["bytes"], sha256: j["sha256"]},
         gz: %{key: key, bytes: g["bytes"], sha256: g["sha256"]}
       }}
    else
      _ -> :none
    end
  end

  defp from_row(_), do: :none

  # ---- scheduling ---------------------------------------------------------------

  @doc """
  An item's pages changed: schedule its collections' and its institution's
  exports, debounced (see the moduledoc). Two indexed queries. Never
  raises: it runs on the page-submission path.
  """
  def item_changed(item_id) do
    Repo.all(from ci in CollectionItem, where: ci.item_id == ^item_id, select: ci.collection_id)
    |> Enum.each(&schedule(&1, debounce_s()))

    case Repo.one(from i in Item, where: i.id == ^item_id, select: i.institution_id) do
      nil -> :ok
      id -> schedule({:institution, id}, debounce_s())
    end
  rescue
    e ->
      Logger.warning("collection export scheduling for #{item_id} failed: #{inspect(e)}")
      :ok
  end

  @doc """
  Schedule an export in `delay_s` seconds, unless one is already waiting
  (then that one stands: debouncing never postpones a waiting job).
  """
  def schedule(target, delay_s) do
    target |> target() |> args() |> ExportCollection.new(schedule_in: delay_s) |> Oban.insert()
  end

  @doc "Export as soon as possible, pulling a waiting job forward."
  def request_now(target) do
    target
    |> target()
    |> args()
    |> ExportCollection.new(
      scheduled_at: DateTime.utc_now(),
      replace: [scheduled: [:scheduled_at]]
    )
    |> Oban.insert()
  end

  # ---- generating -----------------------------------------------------------------

  @doc """
  Write a collection's or institution's export, unless its records are
  unchanged since the current one (`force: true` writes anyway). Returns
  `{:ok, export}`, `{:unchanged, export}`, or `:superseded` when another
  generation was recorded while this one was written (this one's file is
  then deleted).
  """
  def generate(c, opts \\ [])

  def generate(%Collection{} = c, opts), do: generate(c, Library.collection_item_ids(c.id), opts)

  def generate(%Institution{} = i, opts), do: generate(i, Institutions.item_ids(i.id), opts)

  defp generate(c, item_ids, opts) do
    fingerprint = Dataset.records_fingerprint(item_ids)
    target = target(c)
    # the row as it is now, not as `c` was loaded
    previous = row_export(target)

    case from_row(previous) do
      {:ok, %{fingerprint: ^fingerprint} = export} ->
        if Keyword.get(opts, :force, false),
          do: write(target, item_ids, fingerprint, previous),
          else: {:unchanged, export}

      _ ->
        write(target, item_ids, fingerprint, previous)
    end
  end

  defp write({kind, id} = target, item_ids, fingerprint, previous) do
    dir = dir()
    File.mkdir_p!(dir)

    generation = "#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"
    key = "#{kind}-#{id}-#{generation}.jsonl.gz"
    tmp = Path.join(dir, key <> ".tmp")

    generated_at = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    try do
      stats = write_file(item_ids, tmp)

      case ExportStore.put(key, tmp) do
        :ok -> :ok
        {:error, e} -> raise "storing export #{key} failed: #{inspect(e)}"
      end

      export = %{
        "schema" => Dataset.schema(),
        "records" => stats.records,
        "items" => length(item_ids),
        "fingerprint" => fingerprint,
        "generated_at" => NaiveDateTime.to_iso8601(generated_at),
        "jsonl" => %{"bytes" => stats.bytes, "sha256" => stats.sha},
        "gz" => %{"key" => key, "bytes" => stats.gz_bytes, "sha256" => stats.gz_sha},
        "previous" => key_of(previous)
      }

      record(target, export, previous)
    after
      File.rm(tmp)
    end
  end

  # The new generation becomes current only if the row still names the
  # generation this one started from (two machines may run a target's job
  # at once): then the generation before that is deleted, else this one.
  defp record({_, id} = target, export, previous) do
    started_from = key_of(previous)

    {n, _} =
      Repo.update_all(
        from(x in schema(target),
          where:
            x.id == ^id and
              fragment(
                "(?->'gz'->>'key') IS NOT DISTINCT FROM ?",
                x.export,
                type(^started_from, :string)
              )
        ),
        set: [export: export]
      )

    if n == 1 do
      discard(previous["previous"])
      from_row(export)
    else
      discard(export["gz"]["key"])
      :superseded
    end
  end

  defp key_of(%{"gz" => %{"key" => key}}), do: key
  defp key_of(_), do: nil

  defp discard(nil), do: :ok

  defp discard(key) do
    with {:error, e} <- ExportStore.delete(key),
         do: Logger.warning("deleting export #{key} failed: #{inspect(e)}")
  end

  # the records, gzipped, to `gz_path`; their uncompressed size and hash counted on the way
  defp write_file(item_ids, gz_path) do
    {:ok, gz_out} = :file.open(gz_path, [:write, :raw, :binary])
    z = :zlib.open()
    # windowBits 31: a gzip container
    :ok = :zlib.deflateInit(z, :default, :deflated, 31, 8, :default)

    try do
      acc = %{
        records: 0,
        bytes: 0,
        gz_bytes: 0,
        sha: :crypto.hash_init(:sha256),
        gz_sha: :crypto.hash_init(:sha256)
      }

      acc =
        item_ids
        |> Dataset.record_batches(config(:batch_size, 500))
        |> Enum.reduce(acc, fn batch, acc ->
          data = batch |> Enum.map(&[Jason.encode_to_iodata!(&1), ?\n]) |> IO.iodata_to_binary()

          acc
          |> Map.update!(:records, &(&1 + length(batch)))
          |> Map.update!(:bytes, &(&1 + byte_size(data)))
          |> Map.update!(:sha, &:crypto.hash_update(&1, data))
          |> write_gz(gz_out, :zlib.deflate(z, data))
        end)

      acc = write_gz(acc, gz_out, :zlib.deflate(z, [], :finish))

      %{
        acc
        | sha: acc.sha |> :crypto.hash_final() |> Base.encode16(case: :lower),
          gz_sha: acc.gz_sha |> :crypto.hash_final() |> Base.encode16(case: :lower)
      }
    after
      :zlib.close(z)
      :file.close(gz_out)
    end
  end

  defp write_gz(acc, file, iodata) do
    data = IO.iodata_to_binary(iodata)
    :ok = :file.write(file, data)

    %{
      acc
      | gz_bytes: acc.gz_bytes + byte_size(data),
        gz_sha: :crypto.hash_update(acc.gz_sha, data)
    }
  end
end
