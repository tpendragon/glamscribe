defmodule GlamScribe.MetricsOptionalTest do
  use ExUnit.Case, async: true
  alias GlamScribe.Metrics

  doctest Metrics, only: [optional_variants: 1, best_reading: 2]

  @ref "⟦Carl Van Doren\n41 Central Park West⟧\n\nWashington crossed the Delaware."

  test "including optional (cancelled) text is not penalized" do
    hyp = "Carl Van Doren\n41 Central Park West\n\nWashington crossed the Delaware."
    assert Metrics.score(hyp, @ref).cer == 0.0
  end

  test "omitting optional text is not penalized either" do
    assert Metrics.score("Washington crossed the Delaware.", @ref).cer == 0.0
  end

  test "partial errors are still scored against the better variant" do
    assert Metrics.score("Washington crossed the Delawar.", @ref).cer > 0.0
    assert Metrics.score("Washington crossed the Delawar.", @ref).cer < 0.1
  end

  test "inline optional words" do
    ref = "Collector of ⟦the⟧ Customs Collection District"
    assert Metrics.score("Collector of Customs Collection District", ref).cer == 0.0
    assert Metrics.score("Collector of the Customs Collection District", ref).cer == 0.0
  end

  test "each optional span counts on its own: some kept, some not" do
    ref = "who took quarters ⟦was billeted⟧ at her house. ⟦Carl Van Doren⟧ C.V.D."
    assert Metrics.score("who took quarters was billeted at her house. C.V.D.", ref).cer == 0.0
    assert Metrics.score("who took quarters at her house. Carl Van Doren C.V.D.", ref).cer == 0.0
    assert Metrics.score_reordered("who took quarters at her house. C.V.D.", ref).cer_ro == 0.0

    assert Metrics.closest_reading("who took quarters at her house. Carl Van Doren C.V.D.", ref) ==
             "who took quarters at her house. Carl Van Doren C.V.D."
  end

  test "reordered scoring honors optional spans" do
    assert Metrics.score_reordered("Washington crossed the Delaware.", @ref).cer_ro == 0.0
  end

  test "markers never leak into normalized text" do
    refute Metrics.normalize("a ⟦b⟧ c") =~ "⟦"
  end

  test "closest_reading picks the variant score/2 used, without markers" do
    with_it = "Carl Van Doren\n41 Central Park West\n\nWashington crossed the Delaware."
    assert Metrics.closest_reading(with_it, @ref) == with_it

    assert Metrics.closest_reading("Washington crossed the Delaware.", @ref) =~
             ~r/\A\s*Washington crossed the Delaware\.\z/

    assert Metrics.closest_reading("x", "plain ref") == "plain ref"
    assert Metrics.closest_reading("x", nil) == nil
  end
end
