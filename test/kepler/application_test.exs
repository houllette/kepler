defmodule Kepler.ApplicationTest do
  use ExUnit.Case, async: false

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :node_memory do
      source(vm: :memory)
      measure(:total)
      fire(when: value > 1_000_000_000_000)
    end
  end

  setup do
    on_exit(fn ->
      Application.stop(:kepler)
      Application.delete_env(:kepler, :watches)
      Application.delete_env(:kepler, :sinks)
      Application.delete_env(:kepler, :tick)
    end)

    :ok
  end

  defp boot!(env) do
    Enum.each(env, fn {key, value} -> Application.put_env(:kepler, key, value) end)
    {:ok, _started} = Application.ensure_all_started(:kepler)
  end

  test "adding the dependency is enough — the tree starts with the host application" do
    boot!(
      watches: Watches,
      sinks: [ops: {Kepler.Sink.Callback, handler: &Function.identity/1}],
      tick: 60_000
    )

    for name <- [Kepler.TaskSupervisor, Kepler.Emitter, Kepler.Registry, Kepler.Poller] do
      assert is_pid(Process.whereis(name)), "#{inspect(name)} did not start"
    end

    assert Enum.map(Kepler.watches(), & &1.name) == [:node_memory]
  end

  test "starts idle when there is nothing configured" do
    {:ok, _started} = Application.ensure_all_started(:kepler)

    assert Kepler.watches() == []
    assert Kepler.status().ticks == 0
  end

  test "enabled: false starts the tree without installing anything" do
    boot!(watches: Watches, sinks: [], enabled: false)
    on_exit(fn -> Application.delete_env(:kepler, :enabled) end)

    assert Kepler.watches() == []
    assert is_pid(Process.whereis(Kepler.Poller))
  end

  test "refuses to boot on invalid configuration rather than running blind" do
    Application.put_env(:kepler, :watches, Enum)

    assert {:error, _reason} = Application.ensure_all_started(:kepler)
  end

  test "a poller crash is repaired without losing the installation" do
    boot!(
      watches: Watches,
      sinks: [ops: {Kepler.Sink.Callback, handler: &Function.identity/1}],
      tick: 60_000
    )

    poller = Process.whereis(Kepler.Poller)
    ref = Process.monitor(poller)
    Process.exit(poller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^poller, :killed}, 1_000

    wait_for(fn -> is_pid(Process.whereis(Kepler.Poller)) end)

    assert Enum.map(Kepler.watches(), & &1.name) == [:node_memory]
    assert Kepler.tick() == :ok
  end

  defp wait_for(check, remaining \\ 100) do
    cond do
      check.() -> :ok
      remaining == 0 -> flunk("condition never became true")
      true -> Process.sleep(10) && wait_for(check, remaining - 1)
    end
  end
end
