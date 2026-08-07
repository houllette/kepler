defmodule Kepler.ConfigTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Kepler.Config

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :memory do
      source(vm: :memory)
      measure(:total)
      fire(when: value > 0)
    end
  end

  describe "defaults" do
    test "are usable without any configuration" do
      config = Config.load(watches: [], sinks: [])

      assert config.enabled == true
      assert config.tick == 1_000

      assert config.buffer ==
               %{max_size: 500, max_in_flight: 4, delivery_timeout: 15_000, drop: :oldest}

      assert config.budget.share == 0.01
      assert config.system_monitor == %{takeover: false}
    end
  end

  describe "watches" do
    test "accept a single module" do
      assert Config.load(watches: Watches, sinks: []).watches == [Watches]
    end

    test "accept a list" do
      assert Config.load(watches: [Watches], sinks: []).watches == [Watches]
    end

    test "reject a module that does not use Kepler" do
      assert_raise ArgumentError, ~r/does not `use Kepler`/, fn ->
        Config.load(watches: Enum, sinks: [])
      end
    end

    test "reject anything that is not a module" do
      assert_raise ArgumentError, ~r/expected a module/, fn ->
        Config.load(watches: ["nope"], sinks: [])
      end
    end
  end

  describe "sinks" do
    test "must be named" do
      assert_raise ArgumentError, ~r/must be named/, fn ->
        Config.load(watches: [], sinks: [{Kepler.Sink.Webhook, url: "https://example.test/x"}])
      end
    end

    test "reject a non-keyword shape" do
      assert_raise ArgumentError, ~r/keyword list/, fn ->
        Config.load(watches: [], sinks: %{ops: Kepler.Sink.Webhook})
      end
    end

    test "accept named entries" do
      sinks = [ops: {Kepler.Sink.Webhook, url: "https://example.test/x"}]

      assert Config.load(watches: [], sinks: sinks).sinks == sinks
    end
  end

  describe "routing" do
    defmodule Routed do
      @moduledoc false
      use Kepler

      watch :routed do
        source(vm: :memory)
        measure(:total)
        sink(:ops)
        fire(when: value > 0)
      end
    end

    test "rejects a watch routed to a sink that is not configured" do
      assert_raise ArgumentError, ~r/routes to sink :ops, which is not configured/, fn ->
        Config.load(
          watches: Routed,
          sinks: [siem: {Kepler.Sink.Callback, handler: &Function.identity/1}]
        )
      end
    end

    test "accepts a watch whose sink exists" do
      config =
        Config.load(
          watches: Routed,
          sinks: [ops: {Kepler.Sink.Callback, handler: &Function.identity/1}]
        )

      assert config.watches == [Routed]
    end
  end

  describe "tick" do
    test "refuses an interval that would make Kepler a profiler" do
      assert_raise ArgumentError, ~r/at least 100 ms/, fn ->
        Config.load(watches: [], sinks: [], tick: 10)
      end
    end

    test "accepts a sensible interval" do
      assert Config.load(watches: [], sinks: [], tick: 5_000).tick == 5_000
    end
  end

  describe "buffer" do
    test "rejects an unknown drop policy" do
      assert_raise ArgumentError, ~r/:oldest or :newest/, fn ->
        Config.load(watches: [], sinks: [], buffer: [drop: :whatever])
      end
    end

    test "rejects a non-positive size" do
      assert_raise ArgumentError, ~r/positive integer/, fn ->
        Config.load(watches: [], sinks: [], buffer: [max_size: 0])
      end
    end

    test "rejects a non-positive delivery timeout" do
      assert_raise ArgumentError, ~r/positive integer/, fn ->
        Config.load(watches: [], sinks: [], buffer: [delivery_timeout: 0])
      end
    end
  end

  describe "budget" do
    test "accepts :infinity to turn shedding off" do
      assert Config.load(watches: [], sinks: [], budget: [share: :infinity]).budget.share ==
               :infinity
    end

    test "normalises an integer share to a float" do
      assert Config.load(watches: [], sinks: [], budget: [share: 1]).budget.share == 1.0
    end

    test "rejects a negative share" do
      assert_raise ArgumentError, ~r/budget/, fn ->
        Config.load(watches: [], sinks: [], budget: [share: -1])
      end
    end
  end

  describe "warnings" do
    test "warns when watches are declared but nothing can receive their events" do
      log = capture_log(fn -> Config.load(watches: Watches, sinks: []) end)

      assert log =~ "no sinks"
    end

    test "stays quiet when there is nothing to deliver" do
      log = capture_log(fn -> Config.load(watches: [], sinks: []) end)

      refute log =~ "no sinks"
    end

    test "stays quiet when disabled" do
      log = capture_log(fn -> Config.load(watches: Watches, sinks: [], enabled: false) end)

      refute log =~ "no sinks"
    end
  end
end
