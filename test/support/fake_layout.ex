defmodule GlamScribe.FakeLayout do
  @moduledoc """
  The layout detector under test (`config :glam_scribe, :layout_detector`).
  A test says what `GlamScribe.Layout.detect/2` returns with `put/1`; the
  answer belongs to the test process and the processes it starts (looked up
  through `$callers`), so async tests don't see each other's. Unset, detection
  fails, as it does without the ONNX model.

      GlamScribe.FakeLayout.put(GlamScribe.FakeLayout.result([%{bbox: [0, 0, 10, 10], label: "text"}]))
      GlamScribe.FakeLayout.put(fn _image, _opts -> {:error, :boom} end)
  """

  @doc "Answer `detect/2` with `result` (a `{:ok, map}` / `{:error, _}` or a 2-arity function)."
  def put(result) do
    Process.put(__MODULE__, result)
    :ok
  end

  @doc "A successful layout of `regions` (maps with `:bbox` and `:label`) on a `width`x`height` image."
  def result(regions, width \\ 500, height \\ 1000) do
    {:ok,
     %{
       width: width,
       height: height,
       model: "stub-layout",
       elapsed_ms: 3,
       regions:
         regions
         |> Enum.with_index()
         |> Enum.map(fn {r, i} -> Map.merge(%{score: 0.9, order: i}, r) end)
     }}
  end

  def available?, do: true

  def detect(image, opts) do
    case lookup() do
      nil -> {:error, :no_layout_stubbed}
      fun when is_function(fun, 2) -> fun.(image, opts)
      result -> result
    end
  end

  defp lookup do
    Enum.find_value([self() | Process.get(:"$callers", [])], fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, d} -> with {_, v} <- List.keyfind(d, __MODULE__, 0), do: v
        nil -> nil
      end
    end)
  end
end
