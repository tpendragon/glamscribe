defmodule GlamScribeWeb.VolunteerCliShTest do
  @moduledoc """
  `browser_worker/cli.sh`, the setup /contribute's terminal command pipes to
  `sh`: run for real, with stand-ins for curl, node, npm and npx that log
  what they're asked (no network).
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../browser_worker/cli.sh", __DIR__)
  @external_resource @script
  [playwright] =
    Regex.run(~r/^PLAYWRIGHT="([^"]+)"/m, File.read!(@script), capture: :all_but_first)

  # the version cli.sh pins (Renovate keeps it at browser_worker/package.json's)
  @playwright playwright

  @moduletag :tmp_dir

  defp exe(path, body) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
  end

  # a fake nodejs.org: a Node tarball whose node/npm/npx log, and its SHASUMS
  defp node_dist(dir, opts) do
    pkg = Path.join(dir, "pkg/node-v24.0.0")

    exe(
      Path.join(pkg, "bin/node"),
      ~s(echo "own-node $* profile=$GLAMSCRIBE_PROFILE" >> "$LOG"\n)
    )

    exe(Path.join(pkg, "bin/npm"), ~s(echo "npm $*" >> "$LOG"\n))

    exe(
      Path.join(pkg, "bin/npx"),
      ~s(echo "npx $* browsers=$PLAYWRIGHT_BROWSERS_PATH" >> "$LOG"\n)
    )

    tarball = Path.join(dir, "node.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", tarball, "-C", Path.join(dir, "pkg"), "node-v24.0.0"])

    sum =
      if opts[:bad_sum],
        do: String.duplicate("0", 64),
        else: :crypto.hash(:sha256, File.read!(tarball)) |> Base.encode16(case: :lower)

    lines =
      for os <- ~w(darwin linux),
          arch <- ~w(arm64 x64),
          do: "#{sum}  node-v24.0.0-#{os}-#{arch}.tar.gz\n"

    File.write!(Path.join(dir, "SHASUMS256.txt"), ["abc  node-v24.0.0.pkg\n" | lines])
    tarball
  end

  defp setup_bin(dir, node) do
    bin = Path.join(dir, "bin")

    exe(Path.join(bin, "curl"), """
    echo "curl $*" >> "$LOG"
    out=""; url=""; o=""
    for a in "$@"; do
      case "$a" in
        -fsSLo) o=1 ;;
        -fsSL) ;;
        *) if [ -n "$o" ] && [ -z "$out" ]; then out="$a"; else url="$a"; fi ;;
      esac
    done
    case "$url" in
      */SHASUMS256.txt) cat "$FIXTURES/SHASUMS256.txt" ;;
      *.tar.gz) cp "$FIXTURES/node.tar.gz" "$out" ;;
      */volunteer/cli.mjs) echo "// cli" > "$out" ;;
      *) exit 22 ;;
    esac
    """)

    # the machine's own node: missing, too old, or fine (with its npm and npx)
    case node do
      :old ->
        exe(Path.join(bin, "node"), "exit 1\n")

      :ok ->
        exe(
          Path.join(bin, "node"),
          ~s{case "$1" in -e) exit 0 ;; esac\necho "system-node $*" >> "$LOG"\n}
        )

      :none ->
        :ok
    end

    if node == :ok do
      exe(Path.join(bin, "npm"), ~s(echo "npm $*" >> "$LOG"\n))
      exe(Path.join(bin, "npx"), ~s(echo "npx $* browsers=$PLAYWRIGHT_BROWSERS_PATH" >> "$LOG"\n))
    end

    bin
  end

  defp run(dir, args, node \\ :none, opts \\ []) do
    node_dist(dir, opts)
    bin = setup_bin(dir, node)
    log = Path.join(dir, "log")
    home = Path.join(dir, "home")
    File.mkdir_p!(home)

    {out, status} =
      System.cmd(opts[:shell] || "sh", [@script | args],
        env: [
          {"PATH", "#{bin}:/usr/bin:/bin"},
          {"HOME", home},
          {"LOG", log},
          {"FIXTURES", dir},
          {"GLAMSCRIBE_NODE_DIST", "https://nodejs.test/dist"},
          {"GLAMSCRIBE_DIR", nil},
          {"GLAMSCRIBE_PROFILE", nil},
          {"PLAYWRIGHT_BROWSERS_PATH", nil}
        ],
        stderr_to_stdout: true
      )

    {out, status, if(File.exists?(log), do: File.read!(log), else: ""),
     Path.join(home, "glamscribe-volunteer")}
  end

  test "without Node.js it fetches its own, checked, into the folder, and runs from there",
       %{tmp_dir: dir} do
    {out, 0, log, home} =
      run(dir, ~w(--token t --models kraken --server http://localhost:4000))

    assert out =~ "no Node.js 18+ here"
    assert log =~ "curl -fsSL https://nodejs.test/dist/SHASUMS256.txt"
    assert log =~ ~r"curl -fsSLo node-v24\.0\.0-(darwin|linux)-(arm64|x64)\.tar\.gz"
    assert File.exists?(Path.join(home, "node/bin/node"))
    refute Path.wildcard(Path.join(home, "*.tar.gz")) != []

    # the script from the server it reads for, a pinned Playwright, Chromium in the folder
    assert log =~ "curl -fsSLo glamscribe-volunteer.mjs http://localhost:4000/volunteer/cli.mjs"
    assert log =~ "npm install --silent --no-audit --no-fund playwright@#{@playwright}"
    assert log =~ "npx playwright install --no-shell chromium browsers=#{home}/browsers"
    assert File.read!(Path.join(home, "package.json")) =~ "private"

    assert log =~
             "own-node glamscribe-volunteer.mjs --token t --models kraken --server http://localhost:4000 profile=#{home}/profile"

    # a second run reuses that Node
    File.rm!(Path.join(dir, "log"))
    {_, 0, again, _} = run(dir, ~w(--token t))
    refute again =~ "SHASUMS256"
    assert again =~ "own-node glamscribe-volunteer.mjs --token t"
  end

  test "a Node.js too old for it is passed over the same way", %{tmp_dir: dir} do
    {_, 0, log, _} = run(dir, ~w(--token t), :old)
    assert log =~ "SHASUMS256"
    assert log =~ "own-node glamscribe-volunteer.mjs --token t"
  end

  test "with Node.js 18+ it uses that, and fetches no Node", %{tmp_dir: dir} do
    {out, 0, log, home} = run(dir, ~w(--token t --server=http://other.test), :ok)
    refute out =~ "no Node.js"
    refute log =~ "SHASUMS256"
    refute File.exists?(Path.join(home, "node"))
    assert log =~ "curl -fsSLo glamscribe-volunteer.mjs http://other.test/volunteer/cli.mjs"
    assert log =~ "system-node glamscribe-volunteer.mjs --token t --server=http://other.test"
  end

  test "a Node.js download that doesn't match its checksum stops it", %{tmp_dir: dir} do
    {out, status, log, home} = run(dir, ~w(--token t), :none, bad_sum: true)
    assert status == 1
    assert out =~ "didn't match nodejs.org's checksum"
    refute File.exists?(Path.join(home, "node"))
    refute log =~ "glamscribe-volunteer.mjs"
  end

  # Debian and Ubuntu's /bin/sh (macOS has it too)
  if System.find_executable("dash") do
    test "it runs under dash as well", %{tmp_dir: dir} do
      {_, 0, log, _} = run(dir, ~w(--token t --server=http://other.test), :none, shell: "dash")
      assert log =~ "SHASUMS256"
      assert log =~ "curl -fsSLo glamscribe-volunteer.mjs http://other.test/volunteer/cli.mjs"
      assert log =~ "own-node glamscribe-volunteer.mjs --token t --server=http://other.test"
    end
  end

  test "it installs the Playwright the volunteer script is tested with" do
    pkg =
      Path.expand("../../browser_worker/package.json", __DIR__) |> File.read!() |> Jason.decode!()

    assert @playwright == pkg["dependencies"]["playwright"]
  end
end
