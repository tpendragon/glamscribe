defmodule GlamScribeWeb.VolunteerCommandTest do
  use ExUnit.Case, async: true

  alias GlamScribeWeb.VolunteerCommand, as: C

  doctest GlamScribeWeb.VolunteerCommand

  @lighton "tpendragon/LightOnOCR-3-1B-ONNX"
  @kraken "tpendragon/kraken-ppocrv6-medium-ONNX"

  defp run_args(command), do: command |> String.split(" | ") |> List.last()

  test "the ticked models by the CLI's short names, in the order given" do
    assert run_args(C.build("t", [@kraken, @lighton], [], "https://glamscribe.com")) ==
             "sh -s -- --token=t --models kraken,lighton-1b"
  end

  test "with no model ticked (or none known) it only sorts pages" do
    assert run_args(C.build("t", [], [], "https://glamscribe.com")) =~ "--models none"

    assert run_args(C.build("t", ["someone/Else-ONNX"], [], "https://glamscribe.com")) =~
             "--models none"
  end

  test "institutions, and a server other than glamscribe.com, are passed on" do
    cmd = C.build("t", [@lighton], ["princeton.edu", "tamu.edu"], "http://localhost:4000")
    assert run_args(cmd) =~ "--institutions princeton.edu,tamu.edu --server http://localhost:4000"
    assert cmd =~ ~r"^curl -fsSL http://localhost:4000/volunteer/cli.sh \| sh -s -- "
    refute C.build("t", [@lighton], [], "https://glamscribe.com") =~ "--server"
  end

  test "a token starting with a dash stays the token's value, not an option" do
    assert C.build("-abc", [@lighton], [], "https://glamscribe.com") =~ " --token=-abc --models "
  end

  test "an unusual token stays one shell word, and is hidden on screen" do
    cmd = C.build("a b'c", [@lighton], [], "https://glamscribe.com")
    assert cmd =~ ~S(--token='a b'\''c' --models)
    shown = C.masked(cmd, "a b'c")
    refute shown =~ "a b"
    assert shown =~ "--token=•••••••• --models lighton-1b"
  end
end
