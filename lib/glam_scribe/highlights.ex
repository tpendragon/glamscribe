defmodule GlamScribe.Highlights do
  @moduledoc """
  Hand-picked pages that volunteers' browsers read well, a few from each
  institution, for the highlights page (`GlamScribeWeb.HighlightsLive`).

  Each was checked by eye against its scan. `excerpt` is the OCR as read
  (lightly trimmed, never corrected); `reading` says honestly how well it went,
  slips included. `source` is what the holding library itself offers as text:
  `:none` when it has no OCR, transcription or text layer of its own, `:weaker`
  when it has OCR and we compared it and ours reads better, `:has` when it has
  text we didn't compare.

  Curated by hand rather than queried, so a re-read page can drift from its
  excerpt; check the page before quoting it elsewhere.
  """

  @enforce_keys [
    :slug,
    :domain,
    :item_id,
    :page,
    :title,
    :byline,
    :image,
    :why,
    :excerpt,
    :reading,
    :source,
    :pipeline
  ]
  # `sizes`: for image servers that only serve fixed sizes (IIIF level 0), the
  # `{thumbnail, large}` size parameters to ask for instead of fitting a box
  defstruct @enforce_keys ++ [sizes: nil]

  @type t :: %__MODULE__{
          slug: String.t(),
          domain: String.t(),
          item_id: String.t(),
          page: pos_integer(),
          title: String.t(),
          byline: String.t(),
          image: String.t(),
          why: String.t(),
          excerpt: String.t(),
          reading: String.t(),
          source: :none | :weaker | :has,
          pipeline: String.t(),
          sizes: {String.t(), String.t()} | nil
        }

  # institutions in the order the page shows them, with display names
  @institutions [
    {"princeton.edu", "Princeton University"},
    {"tamu.edu", "Texas A&M"},
    {"northwestern.edu", "Northwestern"},
    {"harvard.edu", "Harvard"},
    {"columbia.edu", "Columbia"},
    {"cdm17295.contentdm.oclc.org", "HBCU Digital Library"},
    {"getty.edu", "Getty Research Institute"},
    {"brown.edu", "Brown"},
    {"yale.edu", "Yale"},
    {"upenn.edu", "Penn"},
    {"dartmouth.edu", "Dartmouth"},
    {"duke.edu", "Duke"},
    {"stanford.edu", "Stanford"},
    {"cdm17321.contentdm.oclc.org", "Saint Louis University"},
    {"digitalcommonwealth.org", "Digital Commonwealth"}
  ]

  @highlights [
    # ---- Texas A&M -----------------------------------------------------------
    %{
      slug: "de-constructione-mexico-1579",
      domain: "tamu.edu",
      item_id: "95e252ac-e833-44c3-a9fa-b94a3e35f953",
      page: 10,
      title: "De constructione octo partium orationis",
      byline: "Manuel Álvares · Mexico City, Antonio Ricardo, 1579 · Latin",
      image:
        "https://digitalcollections.library.tamu.edu/iiif/2/bf3%2Fimage-utf-8-pl-tamu-010-00010-b57249ff-66f1-4c2d-b518-dfbf273a70c3.jp2",
      why:
        "A Jesuit Latin grammar printed in Mexico City in 1579. Around the woodcut, the motto is printed sideways and upside down, and the model read it from every side.",
      excerpt: """
      DE
      CONSTRV
      CTIONE OCTO
      partium Orationis.
      DVLCE TVVM NOSTRO
      NOMINE NOSTRA SALVS.
      MEXICI.
      Cū Licencia, Apud Antonium Ricardum. Anno
      M. D. LXXIX.\
      """,
      reading:
        "Near-perfect, down to the abbreviation in “Cū”; the one slip is “Lusitanié” for “Lusitani é”. The 350 pages of Latin and Spanish behind it read at about 98–99%.",
      source: :none,
      pipeline: "browser-chandra2"
    },

    # ---- Princeton -----------------------------------------------------------
    %{
      slug: "shakespeare-and-company-opening-day",
      domain: "princeton.edu",
      item_id: "e988ce60-2851-45e7-94d6-62d8c31d8096",
      page: 4,
      title: "Shakespeare and Company logbook: opening day",
      byline: "Sylvia Beach · Paris, 17 November 1919 · handwritten ledger",
      image:
        "https://iiif-cloud.princeton.edu/iiif/2/31%2Ff9%2Fa3%2F31f9a328413a466db2e869bdb8c39d43%2Fintermediate_file",
      why:
        "The cash book from the bookshop's first days: lending-library subscriptions, little magazines and Blake rhyme sheets, in Sylvia Beach's hand.",
      excerpt: """
      Recette
      Sundi 17 November 1919
      A.d.L. Sus. Marcelle Flot - 1 year - 1 vol. | 28
      1 n° Playboy | 2,50
      1 n° Plowshare | 2
      House of Pomegranates | 13
      2 Rhyme sheet - Blake | 1,50
      | 65,00\
      """,
      reading:
        "The ledger's columns, every amount and each day's total are right. Names and dates slip: “Sundi” for Lundi, “Henri Agnier” for Henri Régnier, “Tangewood” for Tanglewood.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "eisenstein-postcard-europa",
      domain: "princeton.edu",
      item_id: "0df29778-b22e-41a4-b65b-9aaa9ce56d6c",
      page: 4,
      title: "Sergei Eisenstein to Sylvia Beach, from the Europa",
      byline: "Sylvia Beach Papers · postcard, c. 1930 · handwritten",
      image:
        "https://iiif-cloud.princeton.edu/iiif/2/f6%2Ffe%2Fff%2Ff6feff137907432dbb76072c9eddc94a%2Fintermediate_file",
      why:
        "The film director, arriving in New York, writes to the woman who published Ulysses. The same folder holds his Christmas card from Mexico.",
      excerpt: """
      In sight of the
      long desired States,
      I send You all
      my love and
      affection.
      Heartily Yours
      On board the "Europa"\
      """,
      reading:
        "His handwriting is read almost perfectly, address block included. The slips are in the printed line and the address: “Bremethaven” for Bremerhaven, “Mell” for Mlle.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "banneker-almanack-1790-census",
      domain: "princeton.edu",
      item_id: "e986c7f4-16bc-4406-bbce-f8e0dc40bf26",
      page: 19,
      title: "Banneker's Almanack: the 1790 census",
      byline: "Benjamin Banneker · Baltimore, for the year 1796 · printed table",
      image:
        "https://iiif-cloud.princeton.edu/iiif/2/1f%2Fd7%2F63%2F1fd763b923344e0f8473c9f5f2c6a19f%2Fintermediate_file",
      why:
        "The almanac of the Black astronomer and surveyor prints the first United States census, column by column, including the number of people enslaved in each state.",
      excerpt: """
      Districts. | Slaves. | TOTAL.
      New-York, | 21,324 | 340,120
      Maryland, | 103,036 | 319,728
      Virginia, | 292,627 | 747,610
      North-Carolina, | 100,572 | 393,751
      South-Carolina, | 107,094 | 249,073\
      """,
      reading:
        "The table is printed sideways and comes out as a clean seven-column table, nearly every figure matching the print. Slips: a damaged Rhode Island figure (“15,99”) and one garbled subtotal row. Princeton's own OCR of this page is unreadable.",
      source: :weaker,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Brown ---------------------------------------------------------------
    %{
      slug: "rights-of-colonies-examined-1765",
      domain: "brown.edu",
      item_id: "d4a09d799f7fd545",
      page: 3,
      title: "The Rights of Colonies Examined",
      byline: "Stephen Hopkins · Providence, William Goddard, 1765",
      image: "https://repository.library.brown.edu/iiif/image/bdr:303439",
      why:
        "Rhode Island's governor argues against the Stamp Act ten years before the Revolution, under an ornamental headpiece and a woodcut initial.",
      excerpt: """
      THE RIGHTS OF COLONIES
      EXAMINED.
      LIBERTY is the greatest blessing that men enjoy, and slavery the heaviest curse that human nature is capable of.\
      """,
      reading:
        "Near-perfect. The long s is read as s throughout, the woodcut “L” rejoins its word, and the italic epigraph from Thomson's Liberty is clean. Only the faint page number is missed.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "memoir-of-cato-pearce-1842",
      domain: "brown.edu",
      item_id: "93532b79cae87c04",
      page: 5,
      title: "Memoir of Cato Pearce, a Man of Color",
      byline: "Pawtucket, 1842 · catalogued at the source as Equiano's narrative",
      image: "https://repository.library.brown.edu/iiif/image/bdr:fydvfpy2",
      why:
        "A formerly enslaved Rhode Islander's life, “taken verbatim from his lips”, printed with his speech intact.",
      excerpt: """
      I was born in the year 1790—in North Kingston, R. I.,—bein’ now fifty-two years old. My father was a slave to James Hazzard; and my mother to Giles Pearce. I can ’member but little about my parents.\
      """,
      reading:
        "Every elided letter is kept, “bein’”, “’member”, “’ligion”, “could n’t”, where OCR usually normalises them away. Only the printer's signature mark is dropped.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Dartmouth -----------------------------------------------------------
    %{
      slug: "natural-history-of-the-ballet-girl-1847",
      domain: "dartmouth.edu",
      item_id: "38f29a0876546616",
      page: 17,
      title: "The Natural History of the Ballet-Girl",
      byline: "Albert Smith, illustrated by A. Henning · London, 1847",
      image:
        "https://collections.dartmouth.edu/xcdas-api/iiif/rainone/tiff_pyr/rainone-comic_05_natural_ballet_1847_017.tif",
      why:
        "A comic sketch of backstage London. The chapter opens with a hand-coloured initial: a dancer on a sea-serpent, curled into the letter P.",
      excerpt: """
      CHAPTER II.
      OF THE BALLET-GIRL’S FIRST STEPS IN LIFE.
      POSSIBLY it has never been your good (or ill) fortune to be much behind the scenes at a theatre.\
      """,
      reading:
        "Exact. The picture-letter is read as the P of “POSSIBLY”, the text is followed around the illustration, and nothing is invented from the picture.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "humbug-lottery-arithmetic-1860",
      domain: "dartmouth.edu",
      item_id: "73058f57503518af",
      page: 12,
      title: "Humbug: the lottery, worked out",
      byline: "Humbug: A Look at Some Popular Impositions · New York, 1860",
      image:
        "https://collections.dartmouth.edu/xcdas-api/iiif/rainone/tiff_pyr/rainone-comic_06_humbug_1860_012.tif",
      why:
        "A Victorian exposé does the sums on a lottery “scheme”, by long multiplication, to show who wins.",
      excerpt: """
      6)456456
      76076 tickets.
      This number of tickets, at $10 each, amounts to . . . $760,760 00
      Whereas the prizes amount to no more than 570,570 00
      Leaving a profit of . . . $190,190 00\
      """,
      reading:
        "Every number on the page is right, the stacked arithmetic included. The only blemishes are cosmetic, such as escaped dollar signs.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Duke ----------------------------------------------------------------
    %{
      slug: "narrative-of-james-watkins-1852",
      domain: "duke.edu",
      item_id: "2e8c6f622452b80d",
      page: 5,
      title: "Narrative of the Life of James Watkins",
      byline: "Bolton, Kenyon & Abbatt, 1852 · second edition",
      image: "https://repository.duke.edu/iiif/ark%3A%2F87924%2Fr4z03dn7r",
      why:
        "A fugitive slave narrative published in England. This copy is inscribed across the title page, apparently by Watkins himself.",
      excerpt: """
      NARRATIVE
      OF THE
      LIFE OF JAMES WATKINS,
      FORMERLY A “CHATTEL” IN MARYLAND, U.S.;
      CONTAINING AN
      ACCOUNT OF HIS ESCAPE FROM SLAVERY\
      """,
      reading:
        "The printed title page is perfect, Cowper's verse and the imprint included. The handwritten inscription, “Thos Hunt from James Watkins”, is only half read.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "mary-eales-receipts-cherry-jam-1733",
      domain: "duke.edu",
      item_id: "b889e1bac17c715d",
      page: 20,
      title: "Mrs. Mary Eales's Receipts: cherry jam",
      byline: "Confectioner to Queen Anne · London, 1733",
      image: "https://repository.duke.edu/iiif/ark%3A%2F87924%2Fr4h13bh3h",
      why:
        "Queen Anne's confectioner on jams and dried cherries, from one of the earliest English books of sweets.",
      excerpt: """
      To make CHERRY-JAM.
      TAKE twelve Pound of ston’d Cherries, boil them, break them as they boil; and when you have boiled all the Juice away, and can see the Bottom of the Pan, put in three Pound of Sugar finely beaten\
      """,
      reading:
        "This page is perfect: long s, drop capitals and small capitals all handled. Other pages of the book are rougher, with a few long s read as f.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Penn ----------------------------------------------------------------
    %{
      slug: "common-sense-norwich-1776",
      domain: "upenn.edu",
      item_id: "2bbc4dc7-a2ce-471a-bbd9-fd7b520ca330",
      page: 5,
      title: "Common Sense",
      byline: "Thomas Paine · Norwich, Judah P. Spooner, 1776",
      image: "https://iiif-images.library.upenn.edu/iiif/3/526c4428-829d-4b92-a6f5-620ef4a405b9",
      why:
        "A 1776 Connecticut printing of the pamphlet that argued for independence, on foxed paper, with an owner's name on the title page.",
      excerpt: """
      Society is produced by our wants, and government by our wickedness; the former promotes our happiness positively, by uniting our affections; the latter negatively, by restraining our vices.\
      """,
      reading:
        "Word-perfect through long s, ct ligatures and worn type. The owner's inscription on the title page is read approximately, as “Geyshom. Bred's Book 1776”.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "tuskegee-im-going-home-children",
      domain: "upenn.edu",
      item_id: "76dee932-874e-4328-b5a7-b022d9e9262e",
      page: 55,
      title: "Tuskegee: “I'm Going Home Children”",
      byline: "Tuskegee Normal and Industrial School: Its Story and Its Songs · c. 1884",
      image: "https://iiif-images.library.upenn.edu/iiif/3/d325abfd-3bdf-4f97-8e01-b334e3134bfa",
      why:
        "A spiritual as sung by the Tuskegee Singers, printed as a two-stave score under a blackletter title.",
      excerpt: """
      I'm Going Home Children.
      CHORUS.
      I'm go - ing home, children, I'm go - ing home, children, I'm
      go - ing home, children, For the an - gels bid a me to come.\
      """,
      reading:
        "The words set under the notes are read with their syllable breaks, and each section is labelled. It wraps them in typesetting markup, and picks up a verse from the facing page.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Yale ----------------------------------------------------------------
    %{
      slug: "childrens-amusements-woodcuts",
      domain: "yale.edu",
      item_id: "47a357907e3c290e",
      page: 17,
      title: "Children's Amusements",
      byline: "New York, Samuel Wood & Sons, c. 1820 · woodcuts",
      image: "https://collections.library.yale.edu/iiif/2/1423518",
      why:
        "Four numbered woodcuts across a spread, each with its moral: air balloons, dressing the doll, playing at horses, stilts.",
      excerpt: """
      13 Playing at Horses.
      Gee-up! gee-ho! how fast they go,
      To warm themselves in frost or snow.
      14 Stilts.
      STILTS are said to be used in some hot countries, to pass over burning sands without annoyance\
      """,
      reading:
        "Exact across both pages, in reading order. On another spread it reads a caption printed sideways beside its woodcut.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "breslaws-last-legacy-1784",
      domain: "yale.edu",
      item_id: "cc24b077febdbda4",
      page: 14,
      title: "Breslaw's Last Legacy, or The Magical Companion",
      byline: "London, 1784 · conjuring tricks",
      image: "https://collections.library.yale.edu/iiif/2/10511693",
      why:
        "An eighteenth-century book of tricks: quicksilver in the dumplings, and a sixpence that falls through a table.",
      excerpt: """
      Another Trick with Quick-silver.
      AN old woman on a Sunday was making dumplings, when two of her grandsons came to see her, and being merrily inclined, while her back was turned, conveyed some quick-silver into the dough\
      """,
      reading:
        "Word-perfect across the spread, long s and running quotation marks included. Only the catchword and signature are dropped.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Texas A&M, continued --------------------------------------------------
    %{
      slug: "doctrina-breve-mexico-1544",
      domain: "tamu.edu",
      item_id: "8e962faa-0c6a-4eef-a7e9-e293b7ef1034",
      page: 10,
      title: "Doctrina breve muy provechosa",
      byline: "Juan de Zumárraga · Mexico City, 1543–44 · Spanish, black letter",
      image:
        "https://digitalcollections.library.tamu.edu/iiif/2/7fb%2Fimage-utf-8-pl-blac-001-00010-3442df71-eae3-4cb7-b01d-e55e7bce92f4.jp2",
      why:
        "One of the first books printed in the Americas: a catechism issued by Mexico's first bishop, set in black letter and dense with scribal abbreviations.",
      excerpt: """
      Pꝛologo.
      Ui vult venire poſt me abneget ſemetipſum. math. xvi.
      cap̄. Nueſtro redēptor Ieſu xp̄o dios y hombre q̄rien¬
      do enſen̄ar a todos los q̄ deſſean ſer ſaluos: dize eneſta
      auctoridad. El que qͥere venir empos de mi niegue a ſi miſmo.\
      """,
      reading:
        "A true diplomatic transcription, about 97–98% right: long s, q̄, xp̄o, ⁊ and the printer's line-end hyphens are all kept as printed. Slips include “viza” for vida and a doubled “y y”.",
      source: :none,
      pipeline: "browser-kraken-ppocr"
    },
    %{
      slug: "arithmetic-notebook-1880",
      domain: "tamu.edu",
      item_id: "78d79a28-e8bd-43cc-95db-7f7bb92d10fc",
      page: 11,
      title: "Arithmetic III, May 1880",
      byline: "A student's class notebook · Texas, 1880 · handwritten",
      image:
        "https://digitalcollections.library.tamu.edu/iiif/2/dbe%2Fimage-arithmetic-0011-aa62f854-8f36-4255-8a24-be60eafd8f91.jp2",
      why:
        "Copperplate class notes on addition and casting out nines, with numbered rules, insertions above the line and words struck out.",
      excerpt: """
      May 25th 1880 -
      Addition - Subtraction - Multiplication
      1. Addition is the process of finding the sum of two or more numbers.
      3. Principles: -1. Only like numbers can be added.\
      """,
      reading:
        "Near-perfect. Words added above the line are put where they belong and struck-out words are left out. The one slip on a second page is a dropped “Mul-” at a line break.",
      source: :none,
      pipeline: "browser-chandra2"
    },

    # ---- Northwestern ----------------------------------------------------------
    %{
      slug: "theatrical-observer-1824",
      domain: "northwestern.edu",
      item_id: "3059eb52-b37d-4a15-bd54-f3bc6e785bda",
      page: 2,
      title: "The Theatrical Observer, 24 May 1824",
      byline: "London playbill · Aldridge Collection",
      image:
        "https://iiif.dc.library.northwestern.edu/iiif/3/947fc63a-ea6e-487a-9779-0de51a414108",
      why:
        "A penny playbill: Drury Lane's Merry Wives of Windsor, with Madame Vestris, and a spectacle called Zoroaster whose scenery is named in Greek capitals.",
      excerpt: """
      Theatre Royal, Drury Lane.
      This Evening the Comedy of
      The Merry Wives of Windsor.
      Sir John Falstaff, Mr DOWTON, Slender, Mr HARLEY, Ford, Mr TERRY\
      """,
      reading:
        "Near-perfect through black-letter headings, small capitals, centred cast lists and the Greek ΕΙΔΩΦΥΣΙΚΟΝ. Black-letter “Covent” comes out as “Cobent”.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "anti-slavery-reporter-1827",
      domain: "northwestern.edu",
      item_id: "084f2251-935b-4602-8236-647db355949a",
      page: 4,
      title: "The Anti-Slavery Monthly Reporter, August 1827",
      byline: "London, 1827 · Aldridge Collection",
      image:
        "https://iiif.dc.library.northwestern.edu/iiif/3/e82eada5-03ee-4b99-8c34-5d8f184c9c96",
      why:
        "An abolitionist paper answers the Demerara planters by quoting the court complaint of an enslaved woman, Minkie, in her own words.",
      excerpt: """
      “Complaint of the woman Minkie, belonging to Thomas C. Jones :—Says, Mr. Jones took her out of the barracks on Tuesday ; ‘ after I got home he sent me to Mr. Henery ; he would not buy me.\
      """,
      reading:
        "Essentially perfect, the small-type footnote, italics and quotation marks inside quotation marks included. Only a pencilled owner's name at the top is garbled.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "paul-robeson-to-amanda-aldridge-1925",
      domain: "northwestern.edu",
      item_id: "81a5843e-d92e-47b0-87aa-8deba4298f24",
      page: 6,
      title: "Paul Robeson to Amanda Aldridge",
      byline: "London, October 1925 · handwritten letter",
      image:
        "https://iiif.dc.library.northwestern.edu/iiif/3/fbe2047f-671d-47b3-b741-32f0a2d72238",
      why:
        "Robeson asks the composer for her song “Summer is de Lovin' Time” for his first concert tour of the United States with Lawrence Brown.",
      excerpt: """
      It is just the song I have been wanting.
      Lawrence Brown and I are going to
      do a concert tour of the United States
      beginning January 5th, 1926, and I
      would love to use that song on
      our regular program.\
      """,
      reading:
        "This page is word-perfect. On the page before, a spread written partly sideways, it slips three times, among them signing him “Paul Robertson”.",
      source: :none,
      pipeline: "browser-chandra2"
    },

    # ---- Harvard ---------------------------------------------------------------
    %{
      slug: "melville-owen-chace-essex",
      domain: "harvard.edu",
      item_id: "0baebd9a0c2fe06a",
      page: 12,
      title: "Melville's notes in the Narrative of the Essex",
      byline: "Herman Melville's copy of Owen Chase's Narrative (1821) · handwritten",
      image: "https://mps.lib.harvard.edu/assets/images/drs:12334816",
      why:
        "In his own copy of the shipwreck story behind Moby-Dick, Melville writes down “what I know of Owen Chace”, the first mate he once saw at sea.",
      excerpt: """
      with a handsome
      face for a Yankee, & expressive
      of great uprightness & calm
      unostentatious courage. His
      whole appearance impressed me
      pleasantly.\
      """,
      reading:
        "Impressive for Melville's notoriously hard hand, but not clean: about one misread every couple of lines, such as “frumpish-looking” for prepossessing-looking and “Norman Melville”.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "winthrop-lecture-on-earthquakes-1755",
      domain: "harvard.edu",
      item_id: "eefbe0b14ec7ba38",
      page: 7,
      title: "A Lecture on Earthquakes",
      byline: "John Winthrop · Boston, Edes & Gill, 1755",
      image: "https://mps.lib.harvard.edu/assets/images/drs:492898092",
      why:
        "Read at Harvard a week after the 1755 Cape Ann earthquake; its appendix defends Franklin's “innocent and injured iron-points”, the lightning rods.",
      excerpt: """
      LECTURE ON
      EARTHQUAKES;
      Read in the Chapel of Harvard-College in Cambridge, N. E. November 26th 1755.
      On Occasion of the great EARTHQUAKE which shook NEW-ENGLAND the Week before.\
      """,
      reading:
        "Near-perfect, small capitals and italics included; one long s is read as f (“Hollifian”). Harvard's own OCR reads most long s as f (“fubftance”), so this is a clear upgrade.",
      source: :weaker,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Columbia --------------------------------------------------------------
    %{
      slug: "the-new-negro-september-1919",
      domain: "columbia.edu",
      item_id: "19501b678d82ff78",
      page: 1,
      title: "The New Negro, September 1919",
      byline: "Hubert H. Harrison, editor · Harlem, 1919",
      image: "https://triclops.library.columbia.edu/iiif/2/standard/cul:gxd2547fw7",
      sizes: {"603,768", "1005,1280"},
      why:
        "The cover of Hubert Harrison's radical monthly, “a Monthly Magazine of a Different Sort”, with its contents and manifesto, on a charred and torn sheet.",
      excerpt: """
      THE NEW NEGRO
      A Monthly Magazine of a Different Sort
      New Series, Vol. 4. No. 1. SEPTEMBER 1919
      Published by Hubert H. Harrison and August Valentine Bernier
      EDITORIALS:
      Negro Culture and the Negro College\
      """,
      reading:
        "Near-perfect, two columns in the right order, with words at the burnt edge read correctly. Inside, a pencilled byline is misread as “Hubert Hanson”.",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },
    %{
      slug: "hell-gate-pilot-monopoly",
      domain: "columbia.edu",
      item_id: "dad61004d62a6a35",
      page: 5,
      title: "The Hell Gate pilot monopoly",
      byline: "New York pamphlet, after 1865",
      image: "https://triclops.library.columbia.edu/iiif/2/standard/cul:dncjsxksv2",
      sizes: {"506,768", "843,1280"},
      why:
        "A furious pamphlet against the law forcing ships through the East River's Hell Gate to hire a pilot, tug or no tug.",
      excerpt: """
      punishing the violators of this law with a fine of one hundred dollars and imprisonment for sixty days! That is just as though the Common Council had commanded that anybody who crosses Alderman Loew’s bridge should do so only on the arm of a policeman.\
      """,
      reading:
        "Perfect, the italics included, and it ignores the facing page showing at the edge of the scan. On another page, one footnote year is wrong (“1885” for 1865).",
      source: :none,
      pipeline: "browser-lighton3-1b"
    },

    # ---- HBCU Digital Library --------------------------------------------------
    %{
      slug: "ella-sheppard-moore-1914",
      domain: "cdm17295.contentdm.oclc.org",
      item_id: "e2bc6a1dfd602df5",
      page: 1,
      title: "Mrs. Ella Sheppard Moore",
      byline: "Fisk University News, 1914 · Fisk University",
      image: "https://cdm17295.contentdm.oclc.org/iiif/2/FUPP:1254",
      why:
        "The life of an original Fisk Jubilee Singer, born into slavery in 1851, with her own account of how the singers set out to “sing the money out of the hearts and pockets of the people”.",
      excerpt: """
      MRS. Ella Sheppard Moore, the daughter of a slave belonging to the Sheppards of Okolona, Mississippi, was born February 4, 1851. The father purchased his freedom and was promised the possession of his wife and daughter\
      """,
      reading:
        "Near-perfect on both pages, through a large watermark and text showing through from the facing page. We found no misreads in the body text.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "fisk-jubilee-singers-1896",
      domain: "cdm17295.contentdm.oclc.org",
      item_id: "a7a030668034a718",
      page: 1,
      title: "The Jubilee Singers of 1896",
      byline: "American Missionary Association broadside · Fisk University",
      image: "https://cdm17295.contentdm.oclc.org/iiif/2/FUPP:644",
      why:
        "A group portrait of the 1896 singers, Ella Sheppard Moore among them, beside a column counting what Fisk's graduates became.",
      excerpt: """
      THE JUBILEE SINGERS OF 1896.
      (All of them Graduates of our Southern Schools.)
      In 32 years 12,000 young people have studied in "Fisk University" alone, of which 325 have graduated; of these graduates there are
      21 Ministers,
      97 Teachers,
      13 Physicians,\
      """,
      reading:
        "Near-perfect, the narrow sidebar and photo captions included. Only a line cut off at the foot runs into the next.",
      source: :none,
      pipeline: "browser-chandra2"
    },

    # ---- Getty -----------------------------------------------------------------
    %{
      slug: "graves-to-fellows-xanthian-marbles-1842",
      domain: "getty.edu",
      item_id: "0f0f039196e5132e",
      page: 8,
      title: "Captain Graves to Charles Fellows, on the Xanthian Marbles",
      byline: "HMS Beacon, off Macri, 14 February 1842 · handwritten letter",
      image: "https://media.getty.edu/iiif/image/3df652b9-1561-4c82-b1bf-44d1145f30cf",
      why:
        "The sculptures from Xanthos, now in the British Museum, sit packed in cases waiting for a ship. The source catalogues this letter only as “Item 1”, so the OCR is the first way to know what it says.",
      excerpt: """
      I think it desirable to mention my impressions with respect to the safety of the Marbles which are packed up in cases, and which I hear you intend leaving under the care of the Aya of Bornas, until efficient means can be obtained for their removal to England\
      """,
      reading:
        "The running text reads well, about 95% right, but names and Turkish terms are unreliable: “Maine” for Macri, “Mr Ireland” for Mr Freeland, “Bornas” for Fornas.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "fellows-lycian-inscriptions-fee-1841",
      domain: "getty.edu",
      item_id: "4f437c5f04d0c1c2",
      page: 3,
      title: "What the Lycian inscriptions were worth",
      byline: "London, June 1841 · handwritten letter",
      image: "https://media.getty.edu/iiif/image/caea5a2d-f414-4188-9cf4-0460d8c9f256",
      why:
        "The scholar who edited the Greek inscriptions for Fellows's book on Lycia argues, politely, that twenty guineas was not enough.",
      excerpt: """
      I never thought however, but that my contributions to Mr. Fellows' work would be remunerated the same as literary contributions generally are, at a fixed price per sheet.\
      """,
      reading:
        "Very good on a continental hand with heavy show-through, which it ignores. Two small slips on this page: “her important work” for his, “belay” for bely.",
      source: :none,
      pipeline: "browser-chandra2"
    },

    # ---- Stanford --------------------------------------------------------------
    %{
      slug: "bibliography-of-the-hawaiian-islands-1869",
      domain: "stanford.edu",
      item_id: "1bf0449e089639da",
      page: 21,
      title: "Bibliography of the Hawaiian Islands",
      byline: "James Hunnewell · Boston, 1869 · English and Hawaiian",
      image: "https://stacks.stanford.edu/image/iiif/mt515nn2753%2F0024",
      why:
        "Early Hawaiian printing, book by book: missionary readers, dictionaries and tracts, their Hawaiian titles mixed with English, French and Spanish.",
      excerpt: """
      ANDREWS (Rev. LORRIN).—A Dictionary of the Hawaiian Language, to which is appended an English Hawaiian Vocabulary
      —— and GREEN (Rev. J. S.) Palapala Heluhelu. Reading Book. Lahainaluna, 1842.\
      """,
      reading:
        "Near-perfect, italics and the dashes standing for a repeated name included. One Hawaiian title slips (“AOROKU” for Aohoku).",
      source: :has,
      pipeline: "browser-lighton3-1b"
    },

    # ---- Saint Louis University ------------------------------------------------
    %{
      slug: "walter-ong-route-book-1950",
      domain: "cdm17321.contentdm.oclc.org",
      item_id: "76d8f73b8c6c5d35",
      page: 11,
      title: "Walter J. Ong's Route Book",
      byline: "Research diary, Ireland, 1950 · handwritten",
      image: "https://cdm17321.contentdm.oclc.org/iiif/2/ong:887",
      why:
        "The diary the media theorist kept while hunting Petrus Ramus through Europe's libraries, with footnotes, insertions and a pencil sketch.",
      excerpt: """
      night, on to Killarney by bus. At Killarney, stayed at Mrs. O'Donoghue's, High Street.
      March 22, Wed.
      Mrs. O'Donoghue showed me the lakes and hills in her car —\
      """,
      reading:
        "Very good for cursive: insertions are woven in and the footnote kept. Slips: “Msgr. at Mary Sisters'” for Mass at Mercy Sisters', and “Fergus” for Fergal.",
      source: :none,
      pipeline: "browser-chandra2"
    },
    %{
      slug: "slu-medical-yearbook-1944-honor-roll",
      domain: "cdm17321.contentdm.oclc.org",
      item_id: "74b7ff2ff1bde074",
      page: 7,
      title: "1944 medical yearbook: the honor roll",
      byline: "Saint Louis University School of Medicine, 1944",
      image: "https://cdm17321.contentdm.oclc.org/iiif/2/historicpub:18214",
      why:
        "The wartime dedication: alumni missing in action, those who died in service, and some 860 names in service, in four and five columns.",
      excerpt: """
      MISSING IN ACTION
      Immerman, Harold M.—'33
      Laudicina, August—'36
      Pohlman, Max—'34
      DIED IN SERVICE
      Davis, Paul W.—'39\
      """,
      reading:
        "Very good: columns in the right order, nothing doubled, headings kept, and a handful of surname slips (“Flyn” for Flynn). The library's own transcript of the page is rougher.",
      source: :weaker,
      pipeline: "browser-chandra2"
    },

    # ---- Digital Commonwealth ------------------------------------------------
    %{
      slug: "letter-to-john-biddulph-martin-1897",
      domain: "digitalcommonwealth.org",
      item_id: "e23fe749020e8b95",
      page: 5,
      title: "Letter to John Biddulph Martin",
      byline: "Tewkesbury, 5 March [1897?] · handwritten letter",
      image: "https://iiif.digitalcommonwealth.org/iiif/2/commonwealth:rb68xs84m",
      why:
        "A family letter on an invalid father through the March gales, in a heavy, slanting hand with ink showing through from the other side.",
      excerpt: """
      I am sorry
      to say that he has not
      got on so well for the
      last 4 or 5 days; he has
      been troubled with
      breathlessness at night\
      """,
      reading:
        "This page is essentially perfect, line breaks and hyphens included. The first page is weaker: “Overbury” is read as “Weybury”.",
      source: :none,
      pipeline: "browser-chandra2"
    }
  ]

  @doc "Every highlight, grouped by institution in page order."
  @spec all() :: [t()]
  def all do
    order = @institutions |> Enum.with_index() |> Map.new(fn {{d, _}, i} -> {d, i} end)

    @highlights
    |> Enum.map(&struct!(__MODULE__, &1))
    |> Enum.sort_by(&Map.fetch!(order, &1.domain))
  end

  @doc "The institutions with highlights, in page order: `[%{domain, name, count}]`."
  def institutions do
    counts = Enum.frequencies_by(@highlights, & &1.domain)

    for {domain, name} <- @institutions,
        Map.has_key?(counts, domain),
        do: %{domain: domain, name: name, count: counts[domain]}
  end

  @doc "An institution with highlights, or nil."
  def institution(domain), do: Enum.find(institutions(), &(&1.domain == domain))

  @doc "One institution's highlights."
  def for_institution(domain), do: Enum.filter(all(), &(&1.domain == domain))

  @doc "A highlight by its slug, or nil."
  def get(slug), do: Enum.find(all(), &(&1.slug == slug))

  @doc "The page's image for a card (about 480×640)."
  def thumb_url(%__MODULE__{sizes: {thumb, _}} = h), do: iiif(h, thumb)
  def thumb_url(%__MODULE__{} = h), do: iiif(h, "!480,640")

  @doc "The page's image at reading size (about 1000×1300)."
  def large_url(%__MODULE__{sizes: {_, large}} = h), do: iiif(h, large)
  def large_url(%__MODULE__{} = h), do: iiif(h, "!1000,1300")

  defp iiif(%__MODULE__{image: base}, size), do: "#{base}/full/#{size}/0/default.jpg"
end
