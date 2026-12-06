defmodule GlamScribe.Search.SlotsTest do
  # the slots are global
  use ExUnit.Case, async: false

  alias GlamScribe.Search.Slots

  setup do
    on_exit(fn -> Application.delete_env(:glam_scribe, :search_slots) end)
  end

  defp hold_slot do
    test = self()

    pid =
      spawn(fn ->
        Slots.run(fn ->
          send(test, :holding)

          receive do
            :go -> :ok
          end
        end)

        send(test, :released)
      end)

    assert_receive :holding
    pid
  end

  test "runs in a free slot, and the slot is free again after" do
    Application.put_env(:glam_scribe, :search_slots, 1)
    assert Slots.run(fn -> 1 + 1 end) == {:ok, 2}
    assert Slots.run(fn -> :again end) == {:ok, :again}
  end

  test "busy when every slot is taken, free when it's let go" do
    Application.put_env(:glam_scribe, :search_slots, 1)
    holder = hold_slot()
    assert Slots.run(fn -> :never end) == :busy

    send(holder, :go)
    assert_receive :released
    assert Slots.run(fn -> :now end) == {:ok, :now}
  end

  test "a process that dies frees its slot" do
    Application.put_env(:glam_scribe, :search_slots, 1)
    holder = hold_slot()
    ref = Process.monitor(holder)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
    _ = :sys.get_state(Slots)

    assert Slots.run(fn -> :mine end) == {:ok, :mine}
  end

  test "a slot is freed when the function raises" do
    Application.put_env(:glam_scribe, :search_slots, 1)
    assert_raise RuntimeError, fn -> Slots.run(fn -> raise "boom" end) end
    assert Slots.run(fn -> :fine end) == {:ok, :fine}
  end

  test "a nested run in the same process is busy, not a deadlock" do
    Application.put_env(:glam_scribe, :search_slots, 2)
    assert Slots.run(fn -> Slots.run(fn -> :inner end) end) == {:ok, :busy}
  end
end
