defmodule OcrRunner.VolunteerTest do
  use OcrRunner.DataCase, async: true

  alias OcrRunner.{Repo, Volunteer}
  alias OcrRunner.Library.{Item, Page}

  setup do
    item =
      Repo.insert!(%Item{
        id: "item-1",
        label: "Book",
        manifest_url: "https://example.org/m.json",
        pipeline: "auto",
        route: %{"expected_scripts" => ["latin"], "direction" => "ltr"}
      })

    pages =
      for i <- 0..2 do
        Repo.insert!(%Page{
          item_id: item.id,
          canvas_index: i,
          image_service: "https://iiif.example.org/p#{i}",
          status: "pending"
        })
      end

    %{item: item, pages: pages}
  end

  defp result(text), do: %{text: text, pipeline: "auto", provenance: %{"runtime" => "test"}}

  test "nothing is leasable until an item is offered", %{item: item} do
    assert Volunteer.lease("alice") == :none
    Volunteer.offer_item(item.id)
    assert {:ok, unit} = Volunteer.lease("alice")
    assert unit.canvas_index == 0
    assert unit.expected_scripts == [:latin]
    assert unit.pipeline == "auto"
    assert unit.image_service == "https://iiif.example.org/p0"
    assert DateTime.diff(unit.lease_expires_at, DateTime.utc_now()) > 60
  end

  test "leases go to different workers and expire", %{item: item} do
    Volunteer.offer_item(item.id)
    now = DateTime.utc_now()
    {:ok, a} = Volunteer.lease("alice", now: now)
    {:ok, b} = Volunteer.lease("bob", now: now)
    refute a.page_id == b.page_id

    # alice asking again gets her own lease back, not a third page
    {:ok, a2} = Volunteer.lease("alice", now: now)
    assert a2.page_id == a.page_id

    # after expiry, carol can take alice's page
    later = DateTime.add(now, Volunteer.lease_seconds() + 1)
    {:ok, c} = Volunteer.lease("carol", now: later)
    assert c.page_id == a.page_id
  end

  test "a single trusted contribution is accepted onto the page", %{item: item} do
    Volunteer.offer_item(item.id)
    {:ok, unit} = Volunteer.lease("alice")
    assert {:ok, c} = Volunteer.submit("alice", unit.page_id, result("Hello world"))
    assert c.status == "accepted"

    page = Repo.get!(Page, unit.page_id)
    assert page.status == "done"
    assert page.text == "Hello world"
    assert page.pipeline == "volunteer:auto"
    assert page.stats["worker"] == "alice" and page.stats["runtime"] == "test"
    assert is_nil(page.leased_by)
  end

  test "only the lease holder can submit; settled pages refuse more", %{item: item} do
    Volunteer.offer_item(item.id)
    {:ok, unit} = Volunteer.lease("alice")
    assert {:error, :not_leased} = Volunteer.submit("mallory", unit.page_id, result("spam"))
    {:ok, _} = Volunteer.submit("alice", unit.page_id, result("ok"))
    assert {:error, :already_settled} = Volunteer.submit("bob", unit.page_id, result("late"))
    assert {:error, :not_found} = Volunteer.submit("alice", -1, result("x"))
  end

  test "replicated pages are accepted when workers agree", %{item: item} do
    Volunteer.offer_item(item.id, 2)
    {:ok, u} = Volunteer.lease("alice", item_id: item.id)
    {:ok, c1} = Volunteer.submit("alice", u.page_id, result("The quick brown fox"))
    assert c1.status == "submitted"
    assert Repo.get!(Page, u.page_id).status == "offered"

    # alice won't get the same page twice; bob does
    {:ok, ua} = Volunteer.lease("alice")
    refute ua.page_id == u.page_id
    {:ok, ub} = Volunteer.lease("bob")
    assert ub.page_id == u.page_id

    {:ok, _} = Volunteer.submit("bob", u.page_id, result("The quick brown fox"))
    page = Repo.get!(Page, u.page_id) |> Repo.preload(:contributions)
    assert page.status == "done"
    assert page.stats["contributions"] == 2
    assert Enum.all?(page.contributions, &(&1.status == "accepted"))
  end

  test "replicas that disagree mark the page disputed", %{item: item} do
    Volunteer.offer_item(item.id, 2)
    {:ok, u} = Volunteer.lease("alice")
    {:ok, _} = Volunteer.submit("alice", u.page_id, result("The quick brown fox jumps"))
    {:ok, _} = Volunteer.lease("bob")
    {:ok, _} = Volunteer.submit("bob", u.page_id, result("Lorem ipsum dolor sit amet"))

    page = Repo.get!(Page, u.page_id)
    assert page.status == "disputed"
    assert Repo.get!(Item, item.id).status == "processing"
  end

  test "invalid submissions are rejected without consuming the lease", %{item: item} do
    Volunteer.offer_item(item.id)
    {:ok, u} = Volunteer.lease("alice")
    assert {:error, %Ecto.Changeset{}} = Volunteer.submit("alice", u.page_id, %{text: nil})
    assert Repo.get!(Page, u.page_id).leased_by == "alice"
  end

  test "tokens map to workers with constant-time comparison" do
    Application.put_env(:ocr_runner, Volunteer, tokens: %{"s3cret" => "alice"})
    on_exit(fn -> Application.delete_env(:ocr_runner, Volunteer) end)

    assert Volunteer.worker_for_token("s3cret") == {:ok, "alice"}
    assert Volunteer.worker_for_token("nope") == :error
    assert Volunteer.worker_for_token("") == :error
    assert Volunteer.worker_for_token(nil) == :error
  end

  describe "hidden gold pages" do
    setup %{pages: [p0 | _]} do
      gold =
        Repo.insert!(%Page{
          item_id: "item-1",
          canvas_index: 99,
          image_service: "https://iiif.example.org/gold",
          status: "gold",
          gold_text: "The quick brown fox"
        })

      %{gold: gold, p0: p0}
    end

    test "gold leases look like normal units and score the worker", %{gold: gold, item: item} do
      Volunteer.offer_item(item.id)
      {:ok, unit} = Volunteer.lease("alice", gold: true)
      assert unit.page_id == gold.id
      assert Map.keys(unit) == Map.keys(elem(Volunteer.lease("bob", gold: false), 1))

      {:ok, c} = Volunteer.submit("alice", unit.page_id, result("The quick brown fax"))
      assert c.status == "gold"
      assert_in_delta c.agreement_cer, 1 / 19, 0.01

      # the gold page itself is untouched
      g = Repo.get!(Page, gold.id)
      assert g.status == "gold" and is_nil(g.text) and is_nil(g.leased_by)

      assert %{"alice" => %{gold_pages: 1, mean_cer: cer}} = Volunteer.worker_stats()
      assert_in_delta cer, 1 / 19, 0.01

      # each worker sees a gold page at most once; then real work
      {:ok, next} = Volunteer.lease("alice", gold: true)
      refute next.page_id == gold.id
    end

    test "pages in normal volunteer work are never handed out as gold", %{gold: gold} do
      Repo.update_all(Page, set: [status: "offered"])
      {:ok, unit} = Volunteer.lease("alice", gold: true)
      refute unit.page_id == gold.id
    end

    test "gold_rate 0 never serves gold", %{item: item, gold: gold} do
      Volunteer.offer_item(item.id)
      ids = for w <- ~w(a b c), do: elem(Volunteer.lease(w), 1).page_id
      refute gold.id in ids
    end

    test "import_gold creates hidden items and reuses library pages" do
      eval_pages = [
        %{
          id: "en_print__new_000",
          category: "en_print",
          manifest_id: "4828355f-0000-4000-8000-000000000000",
          canvas_index: 3,
          image_service: "https://iiif.example.org/x",
          ground_truth: "Gold text",
          canvas_id: "c3",
          width: 10,
          height: 20
        },
        %{
          id: "en_print__item-1_000",
          category: "en_print",
          manifest_id: "item-1",
          canvas_index: 0,
          image_service: "ignored",
          ground_truth: "Library page truth"
        },
        %{id: "x", category: "en", manifest_id: "z", canvas_index: 0, ground_truth: nil}
      ]

      assert Volunteer.import_gold(eval_pages) == 2

      hidden = Repo.get!(Item, "4828355f-0000-4000-8000-000000000000")
      assert hidden.status == "gold"
      assert hidden.route["expected_scripts"] == ["latin"]

      refute Enum.any?(OcrRunner.Library.list_items(), fn {i, _, _} ->
               i.id == "4828355f-0000-4000-8000-000000000000"
             end)

      reused = Repo.get_by!(Page, item_id: "item-1", canvas_index: 0)
      assert reused.gold_text == "Library page truth"
      assert reused.image_service == "https://iiif.example.org/p0"
    end
  end
end
