defmodule GlamScribeWeb.Admin.AdminEventsTest do
  @moduledoc """
  The admin LiveViews only mount for admins, but every event re-checks the
  scope (defence in depth), and ingest results arrive as async replies.
  Those paths can't be reached through a mounted admin view, so they are
  exercised on a bare socket.
  """
  use ExUnit.Case, async: true

  alias GlamScribeWeb.Admin.{CollectionsLive, IngestLive, RequestsLive}

  defp socket(scope \\ nil),
    do: %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}, current_scope: scope}}

  defp flash(socket, key), do: Phoenix.Flash.get(socket.assigns.flash, key)

  test "events from a non-admin scope are refused" do
    for mod <- [IngestLive, CollectionsLive, RequestsLive] do
      assert {:noreply, s} = mod.handle_event("anything", %{}, socket())
      assert flash(s, :error) =~ "Only admins"
    end
  end

  describe "IngestLive ingest results" do
    test "manifest HTTP errors and other failures read plainly" do
      {:noreply, s} = IngestLive.handle_async(:ingest, {:ok, {:error, {:http, 404}}}, socket())
      assert flash(s, :error) == "Ingest failed: manifest request returned HTTP 404."
      assert s.assigns.ingesting == nil

      {:noreply, s} = IngestLive.handle_async(:ingest, {:ok, {:error, :weird}}, socket())
      assert flash(s, :error) == "Ingest failed: :weird."
    end

    test "a crashed ingest is reported" do
      {:noreply, s} = IngestLive.handle_async(:ingest, {:exit, :boom}, socket())
      assert flash(s, :error) == "Ingest crashed: :boom."
    end
  end
end
