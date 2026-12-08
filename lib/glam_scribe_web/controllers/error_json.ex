defmodule GlamScribeWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.
  Its bodies follow the API's error envelope (documented on `/data`): an
  `error` code in snake case, here with a `message` in words.

  See config/config.exs.
  """

  @doc """
      iex> GlamScribeWeb.ErrorJSON.render("404.json", %{})
      %{error: "not_found", message: "Not found."}
  """
  def render(template, _assigns) do
    message = Phoenix.Controller.status_message_from_template(template)

    %{
      error: message |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_"),
      message: String.capitalize(message) <> "."
    }
  end
end
