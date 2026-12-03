defmodule GlamScribeWeb.VolunteerCommand do
  @moduledoc """
  The one-line shell command /contribute offers for reading from a terminal
  instead of a tab. It pipes `browser_worker/cli.sh` (served at
  `/volunteer/cli.sh`) to `sh`, which sets up `~/glamscribe-volunteer` (its
  own Node.js if the machine has none, Playwright's Chromium) and runs
  `cli.mjs` with the models and institutions ticked on the page and the
  volunteer's token. Running the same line again later starts it again.
  """

  # the CLI's default --server (browser_worker/cli.mjs, cli.sh)
  @default_server "https://glamscribe.com"

  # the CLI's short names for /contribute's models (cli.mjs's MODELS; a test
  # keeps the two the same)
  @names %{
    "tpendragon/LightOnOCR-3-1B-ONNX" => "lighton-1b",
    "tpendragon/LightOnOCR-3-4B-ONNX" => "lighton-4b",
    "tpendragon/chandra-ocr-2-ONNX" => "chandra",
    "tpendragon/Nemotron-3.5-Parse-ONNX" => "nemotron",
    "tpendragon/kraken-ppocrv6-medium-ONNX" => "kraken"
  }

  @doc "Model id => the CLI's short name."
  def names, do: @names

  @doc """
  The command for `token`, the ticked `models` (ids; unknown ones dropped,
  none = only sort pages) and `institutions` (domains), against `server`.

      iex> GlamScribeWeb.VolunteerCommand.build("tok", ["tpendragon/LightOnOCR-3-1B-ONNX"], [], "https://glamscribe.com")
      "curl -fsSL https://glamscribe.com/volunteer/cli.sh | sh -s -- --token=tok --models lighton-1b"
  """
  def build(token, models, institutions, server) do
    names = for m <- models, n = @names[m], do: n

    # --token=: a token can start with "-", which a separate word would
    # make look like an option
    args =
      [
        "--token=" <> sh(token),
        "--models",
        if(names == [], do: "none", else: Enum.join(names, ","))
      ] ++
        if(institutions == [], do: [], else: ["--institutions", sh(Enum.join(institutions, ","))]) ++
        if(server == @default_server, do: [], else: ["--server", sh(server)])

    Enum.join(["curl -fsSL #{sh(server <> "/volunteer/cli.sh")} | sh -s --" | args], " ")
  end

  @doc """
  `command` with `token` hidden, to show on screen (someone sharing their
  screen shouldn't share their token).

      iex> GlamScribeWeb.VolunteerCommand.masked("node x --token=tok --models none", "tok")
      "node x --token=•••••••• --models none"
  """
  def masked(command, token),
    do: String.replace(command, "--token=" <> sh(token), "--token=••••••••")

  @doc """
  `s` as one shell word: as it is when it's plain, else single-quoted.

      iex> GlamScribeWeb.VolunteerCommand.sh("a-b_c.d/e:f,g")
      "a-b_c.d/e:f,g"
      iex> GlamScribeWeb.VolunteerCommand.sh("it's $HOME")
      "'it'\\\\''s $HOME'"
  """
  def sh(s) do
    if s =~ ~r/\A[A-Za-z0-9._,:\/@%+=-]+\z/,
      do: s,
      else: "'" <> String.replace(s, "'", "'\\''") <> "'"
  end
end
