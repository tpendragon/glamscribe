defmodule GlamScribe.LanguageDetectionTest do
  use ExUnit.Case, async: true

  alias GlamScribe.LanguageDetection, as: L

  doctest GlamScribe.LanguageDetection

  @english """
  While Mr. Agassiz has been engaged in these investigations, the
  collections have been increasing in every direction, and the people of
  the country have shown the greatest interest in the work. It is due to
  the character of the people from whom they come to make the fullest
  acknowledgment of their generosity, and of the help they have given us
  at every step of the journey up the river.
  """

  @spanish """
  En el año de mil ochocientos sesenta y ocho, la expedición llegó a la
  ciudad después de un largo viaje por el río. Los habitantes del pueblo
  recibieron a los viajeros con gran hospitalidad, y les ofrecieron todo lo
  que tenían para que pudieran continuar su camino hacia las montañas del
  interior, donde esperaban encontrar nuevas especies de peces y de aves
  que nadie había descrito todavía en los libros de la época.
  """

  @latin """
  In principio erat verbum et verbum erat apud deum et deus erat verbum.
  Hoc erat in principio apud deum. Omnia per ipsum facta sunt et sine ipso
  factum est nihil quod factum est. In ipso vita erat et vita erat lux
  hominum, et lux in tenebris lucet et tenebrae eam non comprehenderunt.
  Fuit homo missus a deo cui nomen erat Iohannes; hic venit in
  testimonium ut testimonium perhiberet de lumine, ut omnes crederent per
  illum.
  """

  @french """
  Nous sommes arrivés à la ville après un long voyage sur le fleuve. Les
  habitants nous ont reçus avec une grande hospitalité et nous ont offert
  tout ce qu'ils avaient pour que nous puissions continuer notre chemin
  vers les montagnes de l'intérieur, où nous espérions trouver de
  nouvelles espèces de poissons et d'oiseaux que personne n'avait encore
  décrites dans les livres de cette époque.
  """

  test "the Latin-script languages routing cares about, and others" do
    assert L.detect(@english) == {:ok, "English"}
    assert L.detect(@spanish) == {:ok, "Spanish"}
    assert L.detect(@latin) == {:ok, "Latin"}
    assert L.detect(@french) == {:ok, "French"}
  end

  test "too little text, another script, or no text says nothing" do
    assert L.detect(String.slice(@english, 0, 200)) == :unknown
    assert L.detect(String.duplicate("Война и мир. Лев Толстой написал роман. ", 20)) == :unknown
    assert L.detect(String.duplicate("1234 5678 ", 100)) == :unknown
    assert L.detect(nil) == :unknown
  end

  test "a language outside the list says nothing" do
    # mostly English, but Paasaa reads only the first 4000 characters:
    # Russian there, which isn't one of the languages it may name
    russian = String.duplicate("Война и мир. Лев Толстой написал роман. ", 110)
    assert L.detect(russian <> String.duplicate(@english, 20)) == :unknown
  end
end
