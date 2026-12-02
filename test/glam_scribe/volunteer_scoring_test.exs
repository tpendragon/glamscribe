defmodule GlamScribe.VolunteerScoringTest do
  # M4: comparing volunteer text is bounded and done outside transactions
  # "agreement between readings" changes the volunteer config: not async
  use GlamScribe.DataCase, async: false

  alias GlamScribe.{Metrics, Repo, Volunteer}
  alias GlamScribe.Library.Page
  alias GlamScribe.Volunteer.Contribution

  @event [:glam_scribe, :volunteer, :score]

  # score events from this test's processes only
  def handle_event(_event, measurements, meta, test) do
    if self() == test or test in (Process.get(:"$callers") || []),
      do: send(test, {:score, measurements, meta})
  end

  setup do
    id = {__MODULE__, make_ref()}
    :telemetry.attach(id, @event, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(id) end)

    GlamScribe.LibraryFixtures.item!(id: "sc-item", pages: 0)

    page =
      Repo.insert!(%Page{
        item_id: "sc-item",
        canvas_index: 0,
        image_service: "https://iiif.example.org/sc",
        status: "offered",
        route: %{"pipeline" => "browser-lighton3-1b"}
      })

    %{page: page}
  end

  defp reading(text), do: %{"text" => text, "pipeline" => "browser-lighton3-1b"}

  describe "Metrics.bounded_cer/2" do
    test "ordinary text is scored as usual" do
      assert %{cer: cer, outcome: :scored, compared: 19} =
               Metrics.bounded_cer("The quick brown fax", "The quick brown fox")

      assert cer == Metrics.score("The quick brown fax", "The quick brown fox").cer
    end

    test "a long hypothesis is cut to twice the reference (plus slack)" do
      ref = String.duplicate("abcde ", 50)
      hyp = String.duplicate("abcde ", 150)

      assert %{outcome: :truncated, compared: 800, cer: cer} = Metrics.bounded_cer(hyp, ref)
      assert cer == Metrics.score(String.slice(hyp, 0, 800), ref).cer
      assert cer > 1.0
    end

    test "a 200k-character submission against a short reference isn't compared at all" do
      assert Metrics.bounded_cer(String.duplicate("x", 200_000), "Gold text") ==
               %{cer: 1.0, outcome: :too_long, compared: 0}
    end

    test "the reference is capped too" do
      # scored against the first 12 000 characters only
      ref = String.duplicate("a", 12_000) <> String.duplicate("b", 38_000)
      hyp = String.duplicate("a", 100)

      assert %{outcome: :scored, compared: 100, cer: cer} = Metrics.bounded_cer(hyp, ref)
      assert cer == Metrics.score(hyp, String.duplicate("a", 12_000)).cer

      # and so is the length a hypothesis is cut to (2 × 12 000 + 200)
      assert %{outcome: :too_long} = Metrics.bounded_cer(String.duplicate("a", 121_001), ref)
    end
  end

  describe "gold pages" do
    setup %{page: page} do
      page
      |> Ecto.Changeset.change(status: "gold", gold_text: "Gold text", replication: 1)
      |> Repo.update!()

      :ok
    end

    test "a 200k-character submission fails without a comparison, before the transaction",
         %{page: page} do
      {:ok, %{page_id: id}} = Volunteer.lease("vandal", gold: true, browser_only: true)
      assert id == page.id

      {:ok, c} =
        Volunteer.submit("vandal", id, reading(String.duplicate("x", 200_000)),
          browser_only: true
        )

      assert c.status == "gold" and c.agreement_cer == 1.0

      assert_received {:score, %{compared: 0},
                       %{kind: :gold, outcome: :too_long, in_transaction: false}}

      refute_received {:score, _, _}
    end

    test "a submission that will be refused (no lease) costs no comparison", %{page: page} do
      assert {:error, :not_leased} =
               Volunteer.submit("drive-by", page.id, reading(String.duplicate("y", 5_000)))

      refute_received {:score, _, _}
    end

    test "an honest one is scored outside the transaction", %{page: page} do
      {:ok, _} = Volunteer.lease("alice", gold: true)
      {:ok, c} = Volunteer.submit("alice", page.id, reading("Gold text"))
      assert c.agreement_cer == 0.0

      assert_received {:score, %{compared: 9},
                       %{kind: :gold, outcome: :scored, in_transaction: false}}
    end
  end

  describe "agreement between readings" do
    # untrusted readings compared (the default, 1, accepts a single one)
    setup do
      GlamScribe.TestEnv.put_env(
        Volunteer,
        Keyword.put(Volunteer.config(), :untrusted_replication, 2)
      )

      :ok
    end

    test "is computed before the transaction that settles the page", %{page: page} do
      {:ok, _} = Volunteer.lease("ann", browser_only: true)
      {:ok, _} = Volunteer.submit("ann", page.id, reading("Same words here"), browser_only: true)
      # one reading of two: nothing to compare yet
      refute_received {:score, _, _}

      {:ok, _} = Volunteer.lease("bob", browser_only: true)

      {:ok, c} =
        Volunteer.submit("bob", page.id, reading(String.duplicate("junk ", 40_000)),
          browser_only: true
        )

      assert_received {:score, %{compared: 0},
                       %{kind: :agreement, outcome: :too_long, in_transaction: false}}

      assert c.status == "disputed"
      assert Repo.get!(Page, page.id).status == "disputed"
    end

    test "settling again later (an admin rollback) compares what's left, bounded", %{page: page} do
      page |> Ecto.Changeset.change(replication: 2) |> Repo.update!()

      for {w, text} <- [{"ann", "Same words here"}, {"cy", "Same words here"}, {"mal", "Vandal"}] do
        Repo.insert!(%Contribution{
          page_id: page.id,
          worker: w,
          text: text,
          pipeline: "browser-lighton3-1b",
          status: "disputed"
        })
      end

      {:ok, %{readings: 1, pages: 1}} = Volunteer.rollback_worker("mal")
      assert_received {:score, _, %{kind: :agreement, outcome: :scored, in_transaction: true}}
      assert Repo.get!(Page, page.id).status == "done"
    end
  end
end
