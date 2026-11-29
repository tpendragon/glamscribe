defmodule OcrRunner.ScriptModel do
  @moduledoc """
  The crop-level script + orientation classifier (`router/model/script_crops.onnx`,
  see `router/SCRIPT_MODEL.md`) run in-process via Ortex.

  The page classifier (`OcrRunner.RouterModel`) sees a 512 px thumbnail, too
  small to tell Hebrew from Latin or Greek from Cyrillic. This model reads
  224 px windows of the page at 1600 px and 800 px, and votes:
  `windows/1` and `aggregate/3` follow `router/model/script_labels.json`
  (and `router/script_infer.py`) exactly.
  """

  def path,
    do:
      Application.get_env(
        :ocr_runner,
        :script_onnx,
        OcrRunner.Paths.path("router/model/script_crops.onnx")
      )

  def available?, do: File.regular?(path())

  @doc """
  Classify a page image binary. Returns `{:ok, %{"scripts", "has_text",
  "orientation", "orientation_p", "rotate", "shares", "text_windows", "elapsed_ms"}}`;
  `"scripts"` uses the router's script names (Japanese text is han + kana).
  """
  def classify(image) when is_binary(image) do
    with {:ok, raw} <- raw(image) do
      res = aggregate(raw["script"], raw["orientation"], spec())
      {:ok, Map.put(res, "elapsed_ms", raw["elapsed_ms"])}
    end
  end

  @doc """
  The model's per-window outputs for a page image: `%{"script" => [[14 floats]],
  "orientation" => [[4 floats]], "elapsed_ms"}`, exactly what a browser sends
  in a raw route submission (`OcrRunner.PageRouter.classification_from_raw/1`).
  """
  def raw(image) when is_binary(image) do
    {model, spec} = load()

    with {:ok, img} <- StbImage.read_binary(image) do
      t0 = System.monotonic_time(:microsecond)
      {n, crops} = windows(img, spec["windows"])

      input =
        crops
        |> Nx.from_binary(:u8)
        |> Nx.reshape({n, spec["windows"]["size"], spec["windows"]["size"], 3})

      {sp, op} = Ortex.run(model, input)
      to_rows = fn t -> t |> Nx.backend_transfer() |> Nx.to_list() end
      ms = (System.monotonic_time(:microsecond) - t0) / 1000

      {:ok,
       %{
         "script" => to_rows.(sp),
         "orientation" => to_rows.(op),
         "elapsed_ms" => Float.round(ms, 1)
       }}
    end
  rescue
    e -> {:error, {:script_model, Exception.message(e)}}
  end

  @doc "The window/vote contract (`router/model/script_labels.json`), without loading the model."
  def spec do
    case :persistent_term.get({__MODULE__, :spec}, nil) do
      nil ->
        spec =
          Path.join(Path.dirname(path()), "script_labels.json") |> File.read!() |> Jason.decode!()

        :persistent_term.put({__MODULE__, :spec}, spec)
        spec

      spec ->
        spec
    end
  end

  @doc "Window offsets along one axis: stride = size, last window flush with the edge."
  def tiles(n, size) when n <= size, do: [0]

  def tiles(n, size) do
    k = div(n + size - 1, size)
    for i <- 0..(k - 1), do: floor(i * (n - size) / (k - 1) + 0.5)
  end

  @doc "All windows of the page, fine scale first, row-major: `{count, rgb_bytes}`."
  def windows(%StbImage{} = img, wspec) do
    size = wspec["size"]
    img = OcrRunner.RouterModel.to_rgb(img)
    {h, w, _} = img.shape

    crops =
      for side <- wspec["scales"] do
        s = side / max(w, h)
        {nw, nh} = {max(1, round(w * s)), max(1, round(h * s))}
        %StbImage{data: data} = StbImage.resize(img, nh, nw)
        {data, cw, ch} = pad(data, nw, nh, size, wspec["pad_rgb"])

        for y <- tiles(ch, size), x <- tiles(cw, size) do
          for row <- y..(y + size - 1), do: binary_part(data, (row * cw + x) * 3, size * 3)
        end
      end
      |> List.flatten()

    {div(length(crops), size), IO.iodata_to_binary(crops)}
  end

  # paste at (0,0) onto a white canvas at least size x size
  defp pad(data, w, h, size, _rgb) when w >= size and h >= size, do: {data, w, h}

  defp pad(data, w, h, size, rgb) do
    {cw, ch} = {max(w, size), max(h, size)}
    px = :binary.list_to_bin(rgb)
    right = :binary.copy(px, cw - w)
    rows = for y <- 0..(h - 1), do: [binary_part(data, y * w * 3, w * 3), right]
    {IO.iodata_to_binary([rows, :binary.copy(px, cw * (ch - h))]), cw, ch}
  end

  @doc "The vote over per-window probabilities (lists of lists), per script_labels.json."
  def aggregate(script_rows, orient_rows, spec) do
    classes = spec["outputs"]["script"]
    orients = spec["outputs"]["orientation"]
    vote = spec["vote"]
    none = Enum.find_index(classes, &(&1 == "none"))

    kept =
      script_rows
      |> Enum.zip(orient_rows)
      |> Enum.map(fn {p, o} -> {1.0 - Enum.at(p, none), p, o} end)
      |> Enum.filter(fn {t, _, _} -> t >= vote["text_min"] end)

    base = %{"text_windows" => length(kept), "windows" => length(script_rows)}

    if length(kept) < vote["min_text_windows"] do
      Map.merge(base, %{
        "has_text" => false,
        "scripts" => ["none"],
        "shares" => %{},
        "orientation" => 0,
        "orientation_p" => 0.0,
        "orientation_votes" => 0.0,
        "rotate" => 0
      })
    else
      wsum = kept |> Enum.map(&elem(&1, 0)) |> Enum.sum()

      shares =
        kept
        |> Enum.map(fn {t, p, _} ->
          p = List.replace_at(p, none, 0.0)
          z = Enum.sum(p)
          Enum.map(p, &(t * &1 / z))
        end)
        |> Enum.zip_with(&Enum.sum/1)
        |> Enum.map(&(&1 / wsum))

      ranked =
        classes
        |> Enum.zip(shares)
        |> Enum.reject(fn {c, _} -> c == "none" end)
        |> Enum.sort_by(&elem(&1, 1), :desc)

      scripts =
        case for({c, s} <- ranked, s >= vote["share_min"], do: c) do
          [] -> [ranked |> hd() |> elem(0)]
          cs -> cs
        end

      logp =
        kept
        |> Enum.map(fn {t, _, o} -> Enum.map(o, &(t * :math.log(&1 + 1.0e-6))) end)
        |> Enum.zip_with(&Enum.sum/1)

      mx = Enum.max(logp)
      e = Enum.map(logp, &:math.exp(&1 - mx))
      z = Enum.sum(e)
      {po, oi} = e |> Enum.map(&(&1 / z)) |> Enum.with_index() |> Enum.max_by(&elem(&1, 0))

      # the summed probability saturates; the share of windows voting for the
      # orientation is the usable confidence
      votes =
        kept
        |> Enum.filter(fn {_, _, o} -> argmax(o) == oi end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sum()
        |> Kernel./(wsum)

      orientation = Enum.at(orients, oi)

      rotate =
        if orientation != 0 and votes >= vote["rotate_votes"], do: orientation, else: 0

      Map.merge(base, %{
        "has_text" => true,
        "scripts" => router_scripts(scripts),
        "crop_scripts" => scripts,
        "shares" =>
          for({c, s} <- Enum.take(ranked, 4), s >= 0.02, into: %{}, do: {c, Float.round(s, 3)}),
        "orientation" => orientation,
        "orientation_p" => Float.round(po, 3),
        "orientation_votes" => Float.round(votes, 3),
        "rotate" => rotate
      })
    end
  end

  defp argmax(list), do: list |> Enum.with_index() |> Enum.max_by(&elem(&1, 0)) |> elem(1)

  @doc "Crop class \"kana\" means Japanese text, which the router calls han + kana."
  def router_scripts(scripts) do
    scripts |> Enum.flat_map(&if(&1 == "kana", do: ["han", "kana"], else: [&1])) |> Enum.uniq()
  end

  defp load do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        spec = spec()
        model = Ortex.load(path())
        :persistent_term.put(__MODULE__, {model, spec})
        {model, spec}

      loaded ->
        loaded
    end
  end
end
