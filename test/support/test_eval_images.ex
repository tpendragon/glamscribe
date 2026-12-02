defmodule GlamScribe.TestEvalImages do
  @moduledoc "The eval page images some tests read (tag `:eval_images`); not in git."

  @ids ~w(el_print__72a9f7ec_000 he_print__4a88cd39_000 zh_toc__e762a83c_001)

  def ids, do: @ids

  def present?,
    do:
      Enum.all?(
        @ids,
        &File.exists?(Path.join([GlamScribe.Evals.eval_dir(), "images", &1 <> ".jpg"]))
      )
end
