defmodule OcrRunner.MetricsOptionalTest do
  use ExUnit.Case, async: true
  alias OcrRunner.Metrics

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

  test "reordered scoring honors optional spans" do
    assert Metrics.score_reordered("Washington crossed the Delaware.", @ref).cer_ro == 0.0
  end

  test "markers never leak into normalized text" do
    refute Metrics.normalize("a ⟦b⟧ c") =~ "⟦"
  end
end
