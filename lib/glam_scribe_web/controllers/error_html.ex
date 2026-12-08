defmodule GlamScribeWeb.ErrorHTML do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on HTML requests:
  a small page in the site's style for "not found" and "something broke",
  and the plain status message for anything else.

  See config/config.exs.
  """
  use GlamScribeWeb, :html

  def render("404.html", assigns) do
    error_page(
      Map.merge(assigns, %{
        code: 404,
        title: "We can't find that page",
        text:
          "The link may be mistyped, or the page may have moved or been removed. The library is a good place to start again."
      })
    )
  end

  def render("500.html", assigns) do
    error_page(
      Map.merge(assigns, %{
        code: 500,
        title: "Something went wrong on our side",
        text: "Sorry: this page broke while we were building it. Try again in a moment."
      })
    )
  end

  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end

  defp error_page(assigns) do
    assigns = Map.put_new(assigns, :__changed__, nil)

    ~H"""
    <!DOCTYPE html>
    <html lang="en" class="bg-stone-50">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <title>{@title} · GlamScribe</title>
        <link rel="stylesheet" href={~p"/assets/css/app.css"} />
      </head>
      <body class="bg-stone-50 font-sans text-stone-900 antialiased">
        <main
          id="error-page"
          data-status={@code}
          class="mx-auto flex min-h-screen max-w-xl flex-col justify-center px-6 py-16"
        >
          <a href={~p"/"} class="mb-10 flex items-center gap-2 font-semibold tracking-tight">
            <span class="grid size-6 place-items-center rounded bg-stone-900 text-[11px] font-bold text-amber-300">
              Aa
            </span>
            <span class="text-sm">GlamScribe</span>
          </a>
          <p class="text-xs font-semibold uppercase tracking-[0.2em] text-amber-800">
            Error {@code}
          </p>
          <h1 class="mt-2 font-text text-3xl tracking-tight text-stone-900">{@title}</h1>
          <p class="mt-3 leading-relaxed text-stone-700">{@text}</p>
          <p class="mt-8 flex flex-wrap gap-4 text-sm">
            <a
              id="error-library-link"
              href={~p"/"}
              class="inline-flex items-center gap-1.5 rounded-lg bg-stone-900 px-4 py-2 font-semibold text-white transition hover:-translate-y-px hover:bg-stone-700"
            >
              Go to the library
            </a>
            <a
              href={~p"/contribute"}
              class="inline-flex items-center rounded-lg px-4 py-2 font-medium text-stone-700 ring-1 ring-stone-300 transition hover:bg-white"
            >
              Help read pages
            </a>
          </p>
        </main>
      </body>
    </html>
    """
  end
end
