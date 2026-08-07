defmodule Kepler.SystemMonitorTest do
  use Kepler.Case, async: false

  import ExUnit.CaptureLog

  alias Kepler.Event
  alias Kepler.SystemMonitor

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :slow_gc do
      source(system_monitor: {:long_gc, 500})
      fire(immediately)
    end

    watch :very_slow_gc do
      source(system_monitor: {:long_gc, 5_000})
      severity(:critical)
      fire(immediately)
    end

    watch :busy_dist do
      source(system_monitor: :busy_dist_port)
      fire(immediately)
    end
  end

  # The node has exactly one system monitor, so put back whatever was there.
  setup do
    previous = :erlang.system_monitor()

    on_exit(fn ->
      case previous do
        :undefined -> :erlang.system_monitor(:undefined)
        {pid, options} -> if Process.alive?(pid), do: :erlang.system_monitor(pid, options)
      end
    end)

    :ok
  end

  describe "claiming the monitor" do
    test "installs the most sensitive threshold per type" do
      start_kepler!(watches: Watches)

      {owner, options} = :erlang.system_monitor()

      assert owner == Process.whereis(SystemMonitor)
      assert {:long_gc, 500} in options
      assert :busy_dist_port in options
    end

    test "yields to an existing monitor rather than stomping it" do
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)
      :erlang.system_monitor(holder, [{:long_gc, 100}])

      log = capture_log(fn -> start_kepler!(watches: Watches) end)

      assert {^holder, [{:long_gc, 100}]} = :erlang.system_monitor()
      assert Process.whereis(SystemMonitor) == nil
      assert log =~ "already holds this node's system monitor"
      assert log =~ "slow_gc"
    end

    test "claims it anyway when told to" do
      holder = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(holder, :kill) end)
      :erlang.system_monitor(holder, [{:long_gc, 100}])

      start_kepler!(watches: Watches, system_monitor: [takeover: true])

      assert {owner, _options} = :erlang.system_monitor()
      assert owner == Process.whereis(SystemMonitor)
    end

    test "does not start at all when no watch needs it" do
      start_kepler!(watches: [])

      assert Process.whereis(SystemMonitor) == nil
    end
  end

  describe "routing" do
    setup do
      start_kepler!(watches: Watches)
      :ok
    end

    test "fires the watches whose threshold the message actually exceeded" do
      send(SystemMonitor, {:monitor, self(), :long_gc, [timeout: 900, heap_size: 4_000]})

      assert_receive {:kepler_event, %Event{watch: :slow_gc} = event}, 500
      refute_receive {:kepler_event, %Event{watch: :very_slow_gc}}, 100

      assert event.context.tier == 0
      assert Map.has_key?(event.context, :measurement) == false
      assert event.context.detail[:timeout] == 900
    end

    test "fires every watch a large enough message clears" do
      send(SystemMonitor, {:monitor, self(), :long_gc, [timeout: 9_000]})

      assert_receive {:kepler_event, %Event{watch: :slow_gc}}, 500
      assert_receive {:kepler_event, %Event{watch: :very_slow_gc}}, 500
    end

    test "fires threshold-free monitors on any message" do
      send(SystemMonitor, {:monitor, self(), :busy_dist_port, :some_port})

      assert_receive {:kepler_event, %Event{watch: :busy_dist}}, 500
    end

    test "carries the offending process and the watch's static metadata" do
      send(SystemMonitor, {:monitor, self(), :long_gc, [timeout: 9_000]})

      assert_receive {:kepler_event, %Event{watch: :very_slow_gc} = event}, 500

      assert event.severity == :critical
      assert event.context.detail[:pid] =~ "#PID<"
    end
  end

  describe "observed/2" do
    test "reads the value each monitor type reports" do
      assert SystemMonitor.observed(:long_gc, timeout: 612) == 612
      assert SystemMonitor.observed(:long_schedule, timeout: 90) == 90
      assert SystemMonitor.observed(:large_heap, heap_size: 4_000) == 4_000
      assert SystemMonitor.observed(:busy_port, :some_port) == nil
    end
  end
end
