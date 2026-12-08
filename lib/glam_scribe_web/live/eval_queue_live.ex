defmodule GlamScribeWeb.EvalQueueLive do
  @moduledoc """
  Eval queue: start runs, watch queued/executing jobs and in-progress runs.
  Polls every few seconds (evals may run in another OS process, so PubSub
  can't be relied on).
  """
  use GlamScribeWeb, :live_view

  alias GlamScribe.{Evals, Models}
  alias GlamScribe.Accounts.Scope
  alias GlamScribeWeb.UserAuth

  @refresh 3_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@refresh, :refresh)

    {:ok,
     socket
     |> assign(:page_title, "Eval queue")
     |> assign(:pipelines, Models.pipelines() |> Map.keys() |> Enum.sort())
     |> assign(
       :form,
       to_form(%{"pipeline" => "glm", "notes" => "", "layout" => "true", "only" => ""})
     )
     |> load()}
  end

  defp load(socket) do
    socket
    |> assign(:jobs, Evals.queued_jobs())
    |> assign(:running, Evals.running_runs())
    |> assign(:total, Evals.total_pages())
    |> assign(:recent, Evals.list_runs() |> Enum.filter(&(&1.status == "done")) |> Enum.take(8))
  end

  @impl true
  def handle_info(:refresh, socket), do: {:noreply, load(socket)}

  # starting and cancelling runs is for admins; everyone may watch
  @impl true
  def handle_event(event, params, socket) do
    if UserAuth.admin?(socket),
      do: admin_event(event, params, socket),
      else: UserAuth.refuse(socket)
  end

  defp admin_event("enqueue", params, socket) do
    cats =
      case String.trim(params["only"] || "") do
        "" -> nil
        s -> s |> String.split(",") |> Enum.map(&String.trim/1)
      end

    if Map.has_key?(Models.pipelines(), params["pipeline"]) do
      {:ok, _} =
        Evals.enqueue(params["pipeline"],
          notes: blank_to_nil(params["notes"]),
          layout: params["layout"] != "false",
          categories: cats
        )

      {:noreply, socket |> put_flash(:info, "Queued #{params["pipeline"]}.") |> load()}
    else
      {:noreply, put_flash(socket, :error, "Unknown pipeline #{params["pipeline"]}.")}
    end
  end

  defp admin_event("cancel", %{"id" => id}, socket) do
    case Integer.parse(to_string(id)) do
      {id, ""} -> Oban.cancel_job(id)
      _ -> :ok
    end

    {:noreply, load(socket)}
  end

  defp blank_to_nil(s) when s in [nil, ""], do: nil
  defp blank_to_nil(s), do: s

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} section={:evals}>
      <div class="flex flex-col gap-8">
        <div class="flex items-baseline justify-between">
          <h1 class="text-lg font-semibold tracking-tight">Eval queue</h1>
          <.link navigate={~p"/evals"} class="text-sm text-stone-600 hover:underline">← dashboard</.link>
        </div>

        <section
          :if={Scope.admin?(@current_scope)}
          id="start-run"
          class="rounded-lg border border-stone-200 bg-white p-4"
        >
          <h2 class="mb-3 text-sm font-semibold">Start a run</h2>
          <.form
            for={@form}
            id="enqueue-form"
            phx-submit="enqueue"
            class="grid grid-cols-[minmax(0,1fr)] gap-3 sm:grid-cols-5 sm:items-end"
          >
            <.input field={@form[:pipeline]} type="select" label="Pipeline" options={@pipelines} />
            <.input
              field={@form[:layout]}
              type="select"
              label="Mode"
              options={[{"layout regions", "true"}, {"whole page", "false"}]}
            />
            <.input
              field={@form[:only]}
              type="text"
              label="Only categories"
              placeholder="en,ru (blank = all)"
            />
            <.input field={@form[:notes]} type="text" label="Notes" />
            <button
              type="submit"
              class="mb-2 rounded-md bg-stone-900 px-3 py-2 text-sm font-medium text-white hover:bg-stone-700"
            >
              Queue
            </button>
          </.form>
        </section>

        <section>
          <h2 class="mb-2 text-sm font-semibold">In progress</h2>
          <p :if={@running == []} class="text-sm text-stone-500">Nothing running.</p>
          <div
            :for={{run, done} <- @running}
            id={"running-#{run.id}"}
            class="mb-2 rounded-md border border-stone-200 bg-white p-3"
          >
            <div class="flex items-baseline justify-between text-sm">
              <.link navigate={~p"/evals/runs/#{run.id}"} class="font-medium hover:underline">
                #{run.id} {run.pipeline}
              </.link>
              <span class="tabular-nums text-stone-600">{done} / {@total} pages</span>
            </div>
            <div class="mt-2 h-1.5 w-full rounded bg-stone-100">
              <div
                class="h-1.5 rounded bg-stone-800"
                style={"width: #{min(100, round(done * 100 / max(@total, 1)))}%"}
              >
              </div>
            </div>
            <p :if={run.notes} class="mt-1 text-xs text-stone-500">{run.notes}</p>
          </div>
        </section>

        <section>
          <h2 class="mb-2 text-sm font-semibold">Oban :evals queue</h2>
          <p :if={@jobs == []} class="text-sm text-stone-500">Queue empty.</p>
          <div :if={@jobs != []} class="relative overflow-x-auto">
            <table class="w-full text-sm">
              <thead class="text-left text-xs text-stone-500">
                <tr>
                  <th class="py-1">job</th><th>pipeline</th><th>mode</th><th>notes</th><th>state</th><th>
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={j <- @jobs} id={"job-#{j.id}"} class="border-t border-stone-100">
                  <td class="py-1 tabular-nums">{j.id}</td>
                  <td class="font-medium">{j.args["pipeline"]}</td>
                  <td>{if j.args["layout"] == false, do: "whole page", else: "layout"}</td>
                  <td class="text-stone-600">{j.args["notes"]}</td>
                  <td>{j.state}</td>
                  <td class="text-right">
                    <button
                      :if={j.state != "executing" and Scope.admin?(@current_scope)}
                      id={"cancel-#{j.id}"}
                      phx-click="cancel"
                      phx-value-id={j.id}
                      class="text-xs text-red-700 hover:underline"
                    >cancel</button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>

        <section>
          <h2 class="mb-2 text-sm font-semibold">Recently finished</h2>
          <ul id="recent-runs" class="text-sm">
            <li
              :for={r <- @recent}
              id={"recent-#{r.id}"}
              class="flex justify-between border-t border-stone-100 py-1"
            >
              <.link navigate={~p"/evals/runs/#{r.id}"} class="hover:underline">#{r.id} {r.pipeline}</.link>
              <span class="tabular-nums text-stone-600">
                cer_w {get_in(r.summary, ["overall", "cer_w"]) || "–"} · {get_in(r.summary, [
                  "overall",
                  "sec_per_page"
                ])} s/page
              </span>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
