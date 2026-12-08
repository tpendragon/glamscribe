defmodule GlamScribe.CollectionExports do
  @moduledoc """
  Pre-generated bulk downloads of a collection, or of everything from one
  institution: every finished page of its items as `glam_scribe.page/2`
  JSON Lines, written to files that `GET /collections/:slug/pages.jsonl`
  and `GET /institutions/:domain/pages.jsonl` (and `.jsonl.gz`) serve with
  `Plug.Conn.send_file/5`. An export's target is `{:collection, id}` or
  `{:institution, id}`; functions given a bare id mean a collection.

  Why files: building a collection's records takes many queries, and a
  download can be read as slowly as a client likes. Streaming from the
  database while the client reads would keep a pool connection checked out
  for as long as the slowest reader wanted (a handful of stalled downloads
  would exhaust the pool and take the site down). Generation reads the
  database in short keyset-paginated batches (`GlamScribe.Dataset.record_batches/2`),
  never inside a long transaction, and serving touches only the disk.

  ## Files

  In `dir/0` (`config :glam_scribe, :collection_exports_dir`; in prod
  `COLLECTION_EXPORTS_DIR`, default `/tmp/glam_scribe/exports`, so point it
  at a volume to keep exports across deploys — they are regenerated on
  demand otherwise):

      collection-<id>-<generation>.jsonl.gz   the records, gzipped
      collection-<id>.json                    metadata of the current generation
      institution-<id>-...                    the same, for an institution

  Only the gzipped file is kept (about a fifth of the size): a `.jsonl`
  download is the same file sent with `Content-Encoding: gzip` to a client
  that accepts it, and decompressed as it is sent to one that doesn't
  (`GlamScribeWeb.DownloadController`). The metadata keeps the uncompressed
  size and SHA-256 too, for that response's validators.

  The metadata (sizes, SHA-256s, record count, generation time and a
  fingerprint of the records' inputs) is written last, by atomic rename,
  so a reader always sees a complete generation. The previous generation's
  files are kept until the next one, so a request that read the old
  metadata a moment ago can still open its file.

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

  alias GlamScribe.{Cluster, Dataset, Institutions, Library, Repo}
  alias GlamScribe.Library.{Collection, CollectionItem, Institution, Item}
  alias GlamScribe.Workers.ExportCollection

  require Logger

  defp config(key, default),
    do: Application.get_env(:glam_scribe, __MODULE__, []) |> Keyword.get(key, default)

  @doc "Where export files live."
  def dir do
    Application.get_env(:glam_scribe, :collection_exports_dir) ||
      Path.join(System.tmp_dir!(), "glam_scribe_exports")
  end

  def debounce_s, do: config(:debounce_s, 600)

  defp meta_path(target), do: Path.join(dir(), "#{key(target)}.json")

  defp key({kind, id}) when kind in [:collection, :institution], do: "#{kind}-#{id}"

  defp target(%Collection{id: id}), do: {:collection, id}
  defp target(%Institution{id: id}), do: {:institution, id}
  defp target({kind, _} = t) when kind in [:collection, :institution], do: t
  defp target(id) when is_integer(id), do: {:collection, id}

  defp args({:collection, id}), do: %{collection_id: id}
  defp args({:institution, id}), do: %{institution_id: id}

  # ---- reading ------------------------------------------------------------------

  @doc """
  The current export of a collection or institution (or target, or a
  collection's id): `{:ok, export}` or `:none` (never
  generated, or its files are gone, e.g. a fresh tmp dir after a deploy).

  `export`: `%{records:, items:, generated_at: NaiveDateTime, fingerprint:,
  jsonl: %{bytes:, sha256:}, gz: %{path:, bytes:, sha256:}}` (`jsonl`: the
  records uncompressed, which are not on disk).
  """
  def current(target) do
    with {:ok, raw} <- File.read(meta_path(target(target))),
         {:ok, meta} <- Jason.decode(raw),
         {:ok, export} <- from_meta(meta),
         true <- File.regular?(export.gz.path) do
      {:ok, export}
    else
      _ -> :none
    end
  end

  defp from_meta(%{"jsonl" => j, "gz" => g, "generated_at" => at} = m) do
    with {:ok, at} <- NaiveDateTime.from_iso8601(at) do
      {:ok,
       %{
         records: m["records"],
         items: m["items"],
         fingerprint: m["fingerprint"],
         generated_at: at,
         jsonl: %{bytes: j["bytes"], sha256: j["sha256"]},
         gz: file_meta(g)
       }}
    end
  end

  defp from_meta(_), do: :error

  defp file_meta(%{"file" => f, "bytes" => b, "sha256" => s}),
    do: %{path: Path.join(dir(), Path.basename(f)), bytes: b, sha256: s}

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
  `{:ok, export}` or `{:unchanged, export}`.
  """
  def generate(c, opts \\ [])

  def generate(%Collection{} = c, opts), do: generate(c, Library.collection_item_ids(c.id), opts)

  def generate(%Institution{} = i, opts), do: generate(i, Institutions.item_ids(i.id), opts)

  defp generate(c, item_ids, opts) do
    fingerprint = Dataset.records_fingerprint(item_ids)

    result =
      case current(c) do
        {:ok, %{fingerprint: ^fingerprint} = export} ->
          if Keyword.get(opts, :force, false),
            do: write(c, item_ids, fingerprint),
            else: {:unchanged, export}

        _ ->
          write(c, item_ids, fingerprint)
      end

    with {status, _} when status in [:ok, :unchanged] <- result, do: claim(c)
    result
  end

  # ---- which machine has it ---------------------------------------------------------

  # Exports are files on the disk of the machine that generated them. With
  # several machines, the collection (or institution) records which one holds the current
  # export, and a download landing on another machine is replayed there
  # (`fly-replay`, GlamScribeWeb.DownloadController).
  defp claim(%schema{} = c) do
    Repo.update_all(from(x in schema, where: x.id == ^c.id),
      set: [export_machine: Cluster.machine_id(), export_node: Atom.to_string(node())]
    )
  end

  @doc """
  Where a download of a collection or institution should be served: `:here`, or
  `{:elsewhere, machine_id}` when another machine that's still in the
  cluster holds the current export.
  """
  def holder(%{export_machine: m, export_node: n}) do
    me = Cluster.machine_id()

    if is_binary(m) and is_binary(me) and m != me and Cluster.alive?(n),
      do: {:elsewhere, m},
      else: :here
  end

  defp write(c, item_ids, fingerprint) do
    dir = dir()
    File.mkdir_p!(dir)
    previous = current(c)

    generation = "#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}"
    base = "#{key(target(c))}-#{generation}"
    gz = Path.join(dir, base <> ".jsonl.gz")
    tmp = &(&1 <> ".tmp")

    generated_at = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    try do
      stats = write_file(item_ids, tmp.(gz))
      File.rename!(tmp.(gz), gz)

      meta =
        Map.merge(about(c), %{
          "schema" => Dataset.schema(),
          "records" => stats.records,
          "items" => length(item_ids),
          "fingerprint" => fingerprint,
          "generated_at" => NaiveDateTime.to_iso8601(generated_at),
          "jsonl" => %{
            "bytes" => stats.bytes,
            "sha256" => stats.sha
          },
          "gz" => %{
            "file" => Path.basename(gz),
            "bytes" => stats.gz_bytes,
            "sha256" => stats.gz_sha
          }
        })

      meta_path = meta_path(target(c))
      File.write!(tmp.(meta_path), Jason.encode!(meta))
      File.rename!(tmp.(meta_path), meta_path)
      prune(target(c), [gz | files_of(previous)])
      current(c)
    after
      File.rm(tmp.(gz))
    end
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

  defp about(%Collection{} = c), do: %{"collection_id" => c.id, "slug" => c.slug}
  defp about(%Institution{} = i), do: %{"institution_id" => i.id, "domain" => i.domain}

  defp files_of({:ok, export}), do: [export.gz.path]
  defp files_of(:none), do: []

  # drop this target's generations other than the current and previous one
  defp prune(target, keep) do
    keep = MapSet.new(keep, &Path.basename/1)

    dir()
    |> File.ls!()
    |> Enum.filter(&String.starts_with?(&1, key(target) <> "-"))
    |> Enum.reject(&MapSet.member?(keep, &1))
    |> Enum.each(&File.rm(Path.join(dir(), &1)))
  end
end
