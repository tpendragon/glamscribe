defmodule OcrRunner.RouterModel do
  @moduledoc """
  The page classifier (`router/model/router.onnx`) run in-process with
  ONNX Runtime via Ortex: no Python service needed.

  Follows `router/model/labels.json` exactly (same preprocessing and decoding
  rules as `model_server/router_infer.py`), and returns the same map shape as
  the model server's `/route` endpoint, so `OcrRunner.PageRouter` can use
  either.
  """

  defp dir, do: OcrRunner.Paths.path("router/model")

  @doc "Classify a page image (jpeg/png binary). Returns `{:ok, map}` with string keys."
  def classify(image) when is_binary(image) do
    with {:ok, raw} <- raw(image) do
      {ms, raw} = Map.pop(raw, "elapsed_ms")
      {:ok, raw |> decode(spec()) |> Map.put("elapsed_ms", ms)}
    end
  end

  @doc """
  The model's raw head outputs for a page image: `%{head name => [floats]}`
  (plus `"elapsed_ms"`), exactly what a browser sends in a raw route
  submission (`OcrRunner.PageRouter.classification_from_raw/1`).
  """
  def raw(image) when is_binary(image) do
    {model, spec} = load()

    with {:ok, img} <- StbImage.read_binary(image) do
      t0 = System.monotonic_time(:microsecond)
      input = preprocess(img, spec["preprocessing"])
      outputs = model |> Ortex.run(input) |> Tuple.to_list()

      raw =
        spec["outputs"]
        |> Enum.map(& &1["name"])
        |> Enum.zip(Enum.map(outputs, &(&1 |> Nx.backend_transfer() |> Nx.to_flat_list())))
        |> Map.new()

      ms = (System.monotonic_time(:microsecond) - t0) / 1000
      {:ok, Map.put(raw, "elapsed_ms", Float.round(ms, 1))}
    end
  rescue
    e -> {:error, {:router_model, Exception.message(e)}}
  end

  @doc "The decoding contract (`router/model/labels.json`), without loading the model."
  def spec do
    case :persistent_term.get({__MODULE__, :spec}, nil) do
      nil ->
        spec = Path.join(dir(), "labels.json") |> File.read!() |> Jason.decode!()
        :persistent_term.put({__MODULE__, :spec}, spec)
        spec

      spec ->
        spec
    end
  end

  @doc """
  Letterbox to `size`x`size` RGB bytes and return a `{1, size, size, 3}` u8
  tensor. Normalization happens inside `router_uint8.onnx`
  (see `router/export_uint8.py`), so this is pure byte shuffling.
  """
  def preprocess(%StbImage{} = img, pp) do
    size = pp["size"]
    img = to_rgb(img)
    {h, w, _} = img.shape
    s = size / max(w, h)
    {nw, nh} = {max(1, round(w * s)), max(1, round(h * s))}
    %StbImage{data: data} = StbImage.resize(img, nh, nw)

    {left, top} = {div(size - nw, 2), div(size - nh, 2)}
    px = :binary.list_to_bin(pp["pad_rgb"])
    pad = fn n -> :binary.copy(px, n) end
    row_l = pad.(left)
    row_r = pad.(size - nw - left)
    row_w = nw * 3

    rows = for y <- 0..(nh - 1), do: [row_l, binary_part(data, y * row_w, row_w), row_r]

    IO.iodata_to_binary([pad.(top * size), rows, pad.((size - nh - top) * size)])
    |> Nx.from_binary(:u8)
    |> Nx.reshape({1, size, size, 3})
  end

  @doc "8-bit RGB view of a decoded image (grey and alpha expanded/dropped)."
  def to_rgb(%StbImage{shape: {_, _, 3}} = img), do: img

  def to_rgb(%StbImage{shape: {h, w, c}, data: data}) do
    rgb =
      for <<pixel::binary-size(c) <- data>>, into: <<>> do
        case {c, pixel} do
          {1, <<g>>} -> <<g, g, g>>
          {2, <<g, _a>>} -> <<g, g, g>>
          {4, <<r, g, b, _a>>} -> <<r, g, b>>
        end
      end

    StbImage.new(rgb, {h, w, 3})
  end

  @doc "Apply labels.json decoding rules to raw head outputs (batch of 1; lists or tensors)."
  def decode(raw, spec) do
    outs = Map.new(spec["outputs"], &{&1["name"], &1})

    vec = fn name ->
      case raw[name] do
        %Nx.Tensor{} = t -> t |> Nx.reshape({:auto}) |> Nx.to_flat_list()
        l when is_list(l) -> List.flatten(l)
      end
    end

    probs =
      Map.new(outs, fn {name, o} ->
        v = vec.(name)

        p =
          case o["type"] do
            "binary" -> hd(v)
            _ -> o["classes"] |> Enum.map(&to_string/1) |> Enum.zip(v) |> Map.new()
          end

        {name, p}
      end)

    has_text = probs["has_text"] >= Map.get(outs["has_text"], "threshold", 0.5)
    thr = outs["scripts"]["threshold"]
    candidates = Enum.reject(probs["scripts"], fn {c, _} -> c == "none" end)

    scripts =
      cond do
        not has_text ->
          ["none"]

        (passing = for({c, p} <- candidates, p >= thr, do: c)) != [] ->
          # keep labels.json class order
          Enum.filter(outs["scripts"]["classes"], &(&1 in passing))

        true ->
          [candidates |> Enum.max_by(&elem(&1, 1)) |> elem(0)]
      end

    top = fn name -> Enum.max_by(probs[name], &elem(&1, 1)) end
    {material, material_p} = top.("material")
    {layout, layout_p} = top.("layout")
    {orient, orient_p} = top.("orientation")
    orient = String.to_integer(orient)

    rotate =
      if orient != 0 and orient_p >= 0.9 and "hebrew" not in scripts, do: orient, else: 0

    %{
      "probs" => probs,
      "scripts" => scripts,
      "has_text" => has_text,
      "material" => material,
      "material_p" => Float.round(material_p, 3),
      "layout" => layout,
      "layout_p" => Float.round(layout_p, 3),
      "orientation" => orient,
      "orientation_p" => Float.round(orient_p, 3),
      "rotate" => rotate,
      "rotated_text" => probs["rotated_text"] >= Map.get(outs["rotated_text"], "threshold", 0.5)
    }
  end

  # Load once per node; Ortex models are safe to share across processes.
  defp load do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        spec = spec()
        model = Ortex.load(Path.join(dir(), "router_uint8.onnx"))
        :persistent_term.put(__MODULE__, {model, spec})
        {model, spec}

      loaded ->
        loaded
    end
  end
end
