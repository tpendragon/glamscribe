defmodule GlamScribeWeb.Admin.VolunteerLiveTest do
  @moduledoc "/admin/volunteers/:id: what one volunteer has submitted."
  use GlamScribeWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.{Item, Page}
  alias GlamScribe.Volunteer.Contribution

  setup do
    {:ok, bea, _} = Volunteer.register("Bea")

    Repo.insert!(%Item{
      id: "item-v",
      label: "Book",
      manifest_url: "https://example.org/v.json",
      status: "processing"
    })

    page = fn i, gold ->
      Repo.insert!(%Page{item_id: "item-v", canvas_index: i, gold_text: gold})
    end

    reading = fn p, status, text, extra ->
      Repo.insert!(
        struct(
          %Contribution{
            page_id: p.id,
            worker: "Bea",
            pipeline: "browser-lighton3-1b",
            status: status,
            text: text,
            provenance: %{"model" => "LightOnOCR-3 1B", "device" => "webgpu"}
          },
          extra
        )
      )
    end

    accepted = reading.(page.(0, nil), "accepted", "A true reading", %{})

    gold =
      reading.(page.(1, "LIZA LEHMANN. Country Courtship"), "gold", "asdfasdf", %{
        agreement_cer: 0.93
      })

    rejected = reading.(page.(2, nil), "rejected", String.duplicate("x", 900), %{})

    reading.(page.(4, nil), "disputed", "one of two", %{})
    reading.(page.(5, nil), "superseded", "read again since", %{provenance: nil})

    # someone else's
    reading.(page.(3, nil), "accepted", "not Bea's", %{worker: "Cal"})

    %{bea: bea, accepted: accepted, gold: gold, rejected: rejected}
  end

  test "anonymous visitors and non-admins are turned away", %{conn: conn, bea: bea} do
    assert {:error, {:redirect, %{to: "/"}}} = live(conn, ~p"/admin/volunteers/#{bea.id}")
  end

  @tag :admin
  test "a volunteer's readings, newest first, a gold one beside its answer", %{
    conn: conn,
    bea: bea,
    accepted: accepted,
    gold: gold,
    rejected: rejected
  } do
    {:ok, _} = Volunteer.suspend_account(bea.id, "auto: mean gold CER 0.93 over 3 gold pages")

    {:ok, view, _} = live(conn, ~p"/admin/volunteers/#{bea.id}")

    assert has_element?(view, "#volunteer-suspended")
    assert has_element?(view, "#volunteer-suspension", "auto: mean gold CER 0.93")
    assert has_element?(view, "#volunteer-gold", "mean CER 0.930")
    assert has_element?(view, "#volunteer-count-accepted", "1")
    assert has_element?(view, "#volunteer-count-rejected", "1")

    assert has_element?(view, "#readings-#{gold.id}", "asdfasdf")
    assert has_element?(view, "#readings-#{gold.id}", "LIZA LEHMANN. Country Courtship")
    assert has_element?(view, "#readings-#{gold.id}", "CER 0.930")
    assert has_element?(view, "#readings-#{accepted.id} a[href='/items/item-v?page=1']")
    assert has_element?(view, "#readings-#{accepted.id}", "LightOnOCR-3 1B · webgpu")
    # the start of a long text, and how long it is
    assert has_element?(view, "#readings-#{rejected.id}", "900 chars")
    refute render(view) =~ String.duplicate("x", 601)
    refute render(view) =~ "not Bea's"

    # one status only
    view |> element("#status-gold") |> render_click()
    assert_patch(view, ~p"/admin/volunteers/#{bea.id}?status=gold")
    assert has_element?(view, "#readings-#{gold.id}")
    refute has_element?(view, "#readings-#{accepted.id}")

    view |> element("#status-submitted") |> render_click()
    assert has_element?(view, "#readings-empty")

    view |> element("#status-all") |> render_click()
    assert has_element?(view, "#readings-#{accepted.id}")
  end

  @tag :admin
  test "an unknown status shows them all; a command-line token says who issued it", %{
    conn: conn,
    accepted: accepted
  } do
    {:ok, lab, _} = Volunteer.issue_cli_token("lab", "ops@example.com")
    {:ok, view, _} = live(conn, ~p"/admin/volunteers/#{lab.id}")
    assert has_element?(view, "#volunteer-account", "issued by ops@example.com")
    assert has_element?(view, "#readings-empty")
    refute has_element?(view, "#volunteer-suspension")

    {:ok, bea_view, _} =
      live(
        conn,
        ~p"/admin/volunteers/#{Repo.get_by!(Volunteer.Account, name: "Bea").id}?status=x"
      )

    assert has_element?(bea_view, "#readings-#{accepted.id}")
  end

  @tag :admin
  test "no such volunteer: back to /admin", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/admin"}}} = live(conn, ~p"/admin/volunteers/999999")
    assert {:error, {:live_redirect, %{to: "/admin"}}} = live(conn, ~p"/admin/volunteers/abc")
  end

  @tag :admin
  test "the /admin volunteer table links to each one", %{conn: conn, bea: bea} do
    {:ok, view, _} = live(conn, ~p"/admin")

    assert {:ok, _, html} =
             view
             |> element("#volunteer-link-#{bea.id}")
             |> render_click()
             |> follow_redirect(conn)

    assert html =~ "volunteer-readings"
  end
end
