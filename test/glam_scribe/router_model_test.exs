defmodule GlamScribe.RouterModelTest do
  use ExUnit.Case, async: true

  alias GlamScribe.RouterModel

  @spec_json Path.expand("../../router/model/labels.json", __DIR__)
             |> File.read!()
             |> Jason.decode!()
  @pp @spec_json["preprocessing"]

  describe "preprocess/2" do
    test "letterboxes a wide image centered on white padding as u8 NHWC" do
      # 100x50 solid black image -> 512x256 band, 128 rows of padding above and below
      img = StbImage.new(:binary.copy(<<0, 0, 0>>, 100 * 50), {50, 100, 3})
      t = RouterModel.preprocess(img, @pp)

      assert Nx.shape(t) == {1, 512, 512, 3}
      assert Nx.type(t) == {:u, 8}
      assert t[[0, 0, 0]] |> Nx.to_flat_list() == [255, 255, 255]
      assert t[[0, 127, 256]] |> Nx.to_flat_list() == [255, 255, 255]
      assert t[[0, 256, 256]] |> Nx.to_flat_list() == [0, 0, 0]
      assert t[[0, 384, 256]] |> Nx.to_flat_list() == [255, 255, 255]
    end

    test "expands grayscale and drops alpha" do
      gray = StbImage.new(:binary.copy(<<7>>, 4 * 4), {4, 4, 1})
      rgba = StbImage.new(:binary.copy(<<1, 2, 3, 0>>, 4 * 4), {4, 4, 4})

      assert RouterModel.preprocess(gray, @pp)[[0, 256, 256]] |> Nx.to_flat_list() == [7, 7, 7]
      assert RouterModel.preprocess(rgba, @pp)[[0, 256, 256]] |> Nx.to_flat_list() == [1, 2, 3]

      gray_alpha = StbImage.new(:binary.copy(<<9, 0>>, 4 * 4), {4, 4, 2})
      assert RouterModel.to_rgb(gray_alpha).data == :binary.copy(<<9, 9, 9>>, 4 * 4)
    end
  end

  describe "decode/2" do
    defp raw(overrides) do
      zeros = fn n -> Nx.broadcast(0.0, {1, n}) end

      base = %{
        "scripts" => zeros.(14),
        "material" => Nx.tensor([[0.9, 0.02, 0.02, 0.02, 0.02, 0.01, 0.01]]),
        "layout" => Nx.tensor([[0.8, 0.05, 0.05, 0.05, 0.05]]),
        "has_text" => Nx.tensor([[0.99]]),
        "rotated_text" => Nx.tensor([[0.01]]),
        "orientation" => Nx.tensor([[0.97, 0.01, 0.01, 0.01]])
      }

      Map.merge(base, overrides)
    end

    defp scripts(pairs) do
      classes = hd(@spec_json["outputs"])["classes"]
      Nx.tensor([Enum.map(classes, &Map.get(pairs, &1, 0.0))])
    end

    test "scripts above threshold, in class order" do
      r =
        RouterModel.decode(
          raw(%{"scripts" => scripts(%{"hebrew" => 0.8, "latin" => 0.7})}),
          @spec_json
        )

      assert r["scripts"] == ["latin", "hebrew"]
      assert r["material"] == "printed" and r["layout"] == "simple"
      assert r["has_text"] and r["rotate"] == 0
    end

    test "falls back to the best non-none script when none pass" do
      r =
        RouterModel.decode(
          raw(%{"scripts" => scripts(%{"arabic" => 0.3, "none" => 0.4})}),
          @spec_json
        )

      assert r["scripts"] == ["arabic"]
    end

    test "no text -> scripts none" do
      r = RouterModel.decode(raw(%{"has_text" => Nx.tensor([[0.1]])}), @spec_json)
      assert r["scripts"] == ["none"] and r["has_text"] == false
    end

    test "rotates confident non-Hebrew pages, never Hebrew" do
      upside = Nx.tensor([[0.02, 0.02, 0.95, 0.01]])
      latin = scripts(%{"latin" => 0.9})
      hebrew = scripts(%{"hebrew" => 0.9})

      assert RouterModel.decode(raw(%{"orientation" => upside, "scripts" => latin}), @spec_json)[
               "rotate"
             ] == 180

      assert RouterModel.decode(raw(%{"orientation" => upside, "scripts" => hebrew}), @spec_json)[
               "rotate"
             ] == 0

      unsure = Nx.tensor([[0.2, 0.0, 0.8, 0.0]])

      assert RouterModel.decode(raw(%{"orientation" => unsure, "scripts" => latin}), @spec_json)[
               "rotate"
             ] == 0
    end
  end

  @tag :eval_images
  test "classifies a real eval page in-process" do
    img = File.read!(Path.expand("../../evals/images/el_print__72a9f7ec_000.jpg", __DIR__))
    assert {:ok, raw} = RouterModel.raw(img)
    assert is_float(raw["elapsed_ms"])
    r = RouterModel.decode(Map.delete(raw, "elapsed_ms"), RouterModel.spec())
    assert r["has_text"]
    assert r["material"] in hd(tl(@spec_json["outputs"]))["classes"]
    assert is_list(r["scripts"]) and r["scripts"] != []
  end

  test "garbage input is an error, not a crash" do
    assert {:error, _} = RouterModel.raw("not an image")
  end
end
