defmodule GlamScribe.VolunteerAutoFlagTest do
  @moduledoc """
  Self-registered volunteers' single readings are accepted; hidden gold
  pages catch the ones who don't read, who are then suspended and rolled
  back, so their pages go back in the queue (`Volunteer.auto_flag/1`).
  """
  # changes the volunteer config (thresholds): not async
  use GlamScribe.DataCase, async: false

  import GlamScribe.LibraryFixtures, only: [item!: 1]
  alias GlamScribe.{Repo, Volunteer}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.{Account, Contribution}

  @pipeline "browser-lighton3-1b"
  @truth "The quick brown fox jumps over the lazy dog"

  setup do
    item = item!(id: "item-af", label: "Book", pages: 0, pipeline: "auto")

    page =
      Repo.insert!(%Page{
        item_id: item.id,
        canvas_index: 0,
        image_service: "https://iiif.example.org/p0",
        status: "offered",
        route: %{"pipeline" => @pipeline}
      })

    golds =
      for i <- 1..4 do
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: 100 + i,
          image_service: "https://iiif.example.org/g#{i}",
          status: "gold",
          gold_text: @truth,
          route: %{"pipeline" => @pipeline}
        })
      end

    %{item: item, page: page, golds: golds}
  end

  defp reading(text), do: %{text: text, pipeline: @pipeline, provenance: %{"runtime" => "test"}}

  defp read_page(worker, text, gold?) do
    {:ok, %{page_id: id}} = Volunteer.lease(worker, gold: gold?, browser_only: true)
    Volunteer.submit(worker, id, reading(text), browser_only: true)
  end

  test "a self-registered volunteer's single reading is accepted", %{page: page} do
    {:ok, _, _} = Volunteer.register("Solo")
    assert {:ok, %Contribution{status: "accepted"}} = read_page("Solo", "Page text", false)

    assert %Page{status: "done", text: "Page text", pipeline: "volunteer:" <> _} =
             Repo.get!(Page, page.id)
  end

  test "junk on gold pages suspends the volunteer and puts their pages back in the queue",
       %{page: page} do
    {:ok, account, token} = Volunteer.register("Vandal")
    {:ok, _} = read_page("Vandal", "junk junk junk", false)
    assert Repo.get!(Page, page.id).status == "done"

    # two bad gold readings: not enough evidence yet
    {:ok, %{status: "gold"}} = read_page("Vandal", "zzzz", true)
    {:ok, %{status: "gold"}} = read_page("Vandal", "qqqq", true)
    assert is_nil(Repo.get!(Account, account.id).suspended_at)

    # the third does it
    {:ok, %{status: "gold"}} = read_page("Vandal", "xxxx", true)

    account = Repo.get!(Account, account.id)
    assert %DateTime{} = account.suspended_at
    assert account.suspended_by =~ ~r/^auto: mean gold CER [\d.]+ over 3 gold pages$/
    # their token no longer works
    assert Volunteer.authenticate(token) == {:error, :suspended}

    # the page they read is open again, their reading rejected
    assert %Page{status: "offered", text: nil} = Repo.get!(Page, page.id)

    assert [%Contribution{status: "rejected"}] =
             Repo.all(Contribution) |> Enum.reject(&(&1.status == "gold"))
  end

  test "a volunteer who reads gold pages well isn't flagged" do
    {:ok, account, _} = Volunteer.register("Careful")

    for _ <- 1..4,
        do:
          {:ok, %{status: "gold"}} =
            read_page("Careful", "The quick brown fox jumps over the lazy dot", true)

    assert is_nil(Repo.get!(Account, account.id).suspended_at)
    assert Volunteer.auto_flag("Careful") == :ok
  end

  test "admin-issued tokens, configured tokens and suspended accounts aren't auto-flagged" do
    {:ok, trusted, _} = Volunteer.register("Trusted")
    trusted |> Ecto.Changeset.change(admin_issued: true) |> Repo.update!()

    for w <- ["Trusted", "configured-collaborator"],
        _ <- 1..3,
        do: {:ok, %{status: "gold"}} = read_page(w, "nope", true)

    assert Volunteer.auto_flag("Trusted") == :ok
    assert Volunteer.auto_flag("configured-collaborator") == :ok
    assert is_nil(Repo.get!(Account, trusted.id).suspended_at)
  end

  test "the thresholds are configurable" do
    put_config = fn kw ->
      prev = Application.get_env(:glam_scribe, Volunteer, [])
      Application.put_env(:glam_scribe, Volunteer, Keyword.merge(prev, kw))
      on_exit(fn -> Application.put_env(:glam_scribe, Volunteer, prev) end)
    end

    assert Volunteer.flag_cer() == 0.5 and Volunteer.flag_min_gold() == 3
    put_config.(flag_min_gold: 1, flag_cer: 0.85)
    {:ok, account, _} = Volunteer.register("Quick")
    # CER ~0.79 on one gold page: under the raised bar
    {:ok, _} = read_page("Quick", "The quick", true)
    assert is_nil(Repo.get!(Account, account.id).suspended_at)
    # then ~0.98: the mean (~0.88) is over it
    {:ok, _} = read_page("Quick", "x", true)
    assert %DateTime{} = Repo.get!(Account, account.id).suspended_at
  end
end
