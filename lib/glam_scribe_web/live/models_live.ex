defmodule GlamScribeWeb.ModelsLive do
  @moduledoc "What each model the router can pick actually is (`GlamScribe.PipelineInfo`)."
  use GlamScribeWeb, :live_view

  alias GlamScribe.PipelineInfo

  @impl true
  def mount(_params, _session, socket) do
    rows = Enum.map(PipelineInfo.ids(), &{&1, PipelineInfo.get(&1)})
    {:ok, socket |> assign(:page_title, "Models") |> assign(:rows, rows)}
  end

  defp where(:browser), do: "volunteers' browsers"
  defp where(:cli), do: "command-line volunteers (MLX or llama.cpp)"
  defp where(_), do: "—"

  @doc false
  def source_link(source) do
    case Regex.run(~r{^([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)}, source) do
      [_, repo] when not is_nil(repo) ->
        if String.starts_with?(source, "github.com"),
          do: "https://" <> source,
          else: "https://huggingface.co/" <> repo

      _ ->
        nil
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:models}>
      <div class="flex flex-col gap-4">
        <div>
          <h1 class="text-lg font-semibold tracking-tight">Models</h1>
          <p class="mt-1 max-w-3xl text-sm text-stone-600">
            The models the page router can send a page to (on the Contribute page this step is
            called sorting). Routes, the evals matrix and the routing review use the short names;
            this is what's behind them.
          </p>
        </div>
        <div class="grid grid-cols-[minmax(0,1fr)] gap-3 md:grid-cols-2">
          <section
            :for={{id, m} <- @rows}
            id={GlamScribe.PipelineInfo.anchor(id)}
            class="scroll-mt-20 rounded-lg border border-stone-200 bg-white p-4 shadow-sm target:ring-2 target:ring-amber-400"
          >
            <div class="flex items-baseline justify-between gap-2">
              <h2 class="font-semibold">{m.name}</h2>
              <span class={[
                "whitespace-nowrap rounded px-1.5 py-0.5 text-[11px] font-medium",
                if(m.runs == :browser,
                  do: "bg-amber-100 text-amber-900",
                  else: "bg-stone-100 text-stone-600"
                )
              ]}>
                {m.short}
              </span>
            </div>
            <dl class="mt-2 grid grid-cols-[7rem_1fr] gap-x-3 gap-y-1 text-sm">
              <dt :if={m.maker != ""} class="text-stone-500">Made by</dt>
              <dd :if={m.maker != ""}>{m.maker}</dd>
              <dt :if={m.source != ""} class="text-stone-500">Source</dt>
              <dd :if={m.source != ""} class="break-all font-mono text-xs leading-5">
                <%!-- without a known host the source is plain text (no href) --%>
                <a
                  href={source_link(m.source)}
                  class={
                    source_link(m.source) &&
                      "underline decoration-stone-300 hover:decoration-stone-600"
                  }
                >
                  {m.source}
                </a>
              </dd>
              <dt :if={m.size != ""} class="text-stone-500">Size</dt>
              <dd :if={m.size != ""}>{m.size}</dd>
              <dt class="text-stone-500">Reads</dt>
              <dd>{m.reads}</dd>
              <dt class="text-stone-500">Runs in</dt>
              <dd>{where(m.runs)}</dd>
              <dt :if={m.configured != []} class="text-stone-500">Configured</dt>
              <dd :if={m.configured != []} class="font-mono text-xs leading-5">
                <div :for={c <- m.configured}>
                  {c.runtime}: {Enum.join(c.models, " → ")}
                </div>
              </dd>
            </dl>
            <p :if={m.note != ""} class="mt-2 text-xs text-stone-500">{m.note}</p>
            <p class="mt-1 font-mono text-[11px] text-stone-400">pipeline id: {id}</p>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
