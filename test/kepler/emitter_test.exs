defmodule Kepler.EmitterTest do
  use ExUnit.Case, async: false

  alias Kepler.Emitter
  alias Kepler.Event
  alias Kepler.Watch

  defp event(name \\ :example) do
    Event.new(
      Watch.new(
        name: name,
        source: {:vm, :memory},
        tier: 2,
        measure: %{key: :total, aggregate: :gauge}
      ),
      :firing,
      %{value: 1, prev: 0, delta: 1, rate: 1.0, window_ms: 1_000}
    )
  end

  defp start_emitter!(opts) do
    start_supervised!({Task.Supervisor, name: Kepler.TaskSupervisor})

    start_supervised!(
      {Emitter,
       sinks: Keyword.get(opts, :sinks, []),
       buffer:
         Enum.into(Keyword.get(opts, :buffer, []), %{
           max_size: 500,
           max_in_flight: 4,
           delivery_timeout: 15_000,
           drop: :oldest
         })}
    )
  end

  defp forwarding_sink(pid, name \\ :forward) do
    {name, {Kepler.Sink.Callback, handler: &send(pid, {:delivered, &1})}}
  end

  defp blocking_sink(pid, name \\ :blocking) do
    {name,
     {Kepler.Sink.Callback,
      handler: fn event ->
        send(pid, {:started, event})

        receive do
          :release -> :ok
        after
          2_000 -> :ok
        end
      end}}
  end

  describe "delivery" do
    test "hands every event to every sink" do
      start_emitter!(sinks: [forwarding_sink(self()), forwarding_sink(self(), :second)])

      Emitter.emit(event())

      assert_receive {:delivered, %Event{watch: :example}}
    end

    test "counts what it delivered" do
      start_emitter!(sinks: [forwarding_sink(self())])

      Emitter.emit(event())
      assert_receive {:delivered, _event}
      assert Emitter.drain() == :ok

      assert Emitter.stats().delivered == 1
    end

    test "a failing sink is counted, not fatal" do
      start_emitter!(
        sinks: [boom: {Kepler.Sink.Callback, handler: fn _event -> raise "nope" end}]
      )

      Emitter.emit(event())
      assert Emitter.drain() == :ok

      assert Process.alive?(Process.whereis(Emitter))
      assert Emitter.stats().delivered == 1
    end
  end

  describe "fan-out across sinks" do
    test "delivers to every routed sink concurrently, not one after another" do
      # Both sinks block until released. Under sequential delivery only the
      # first would ever start.
      start_emitter!(sinks: [blocking_sink(self(), :a), blocking_sink(self(), :b)])

      Emitter.emit(event())

      assert_receive {:started, _first}, 500
      assert_receive {:started, _second}, 500

      send_release()
      assert Emitter.drain(1_000) == :ok
    end

    test "a raising sink does not stop its siblings receiving the event" do
      start_emitter!(sinks: [{:boom, {Kepler.RaisingSink, []}}, forwarding_sink(self(), :good)])

      Emitter.emit(event(:fanned_out))

      assert_receive {:delivered, %Event{watch: :fanned_out}}, 500
    end

    test "records a crashed sink without failing the whole delivery" do
      :telemetry.attach(
        "exception-test",
        [:kepler, :delivery, :exception],
        fn _e, measurements, metadata, pid -> send(pid, {:exception, measurements, metadata}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach("exception-test") end)

      start_emitter!(sinks: [{:boom, {Kepler.RaisingSink, []}}, forwarding_sink(self(), :good)])

      Emitter.emit(event())

      assert_receive {:exception, %{count: 1}, %{sink: :boom}}, 500
      assert_receive {:delivered, _event}, 500
      assert Emitter.drain(1_000) == :ok

      # The event as a whole was delivered — one sink out of two failed, and
      # that is the sink's failure, not the event's.
      assert Emitter.stats().delivered == 1
    end

    test "kills a wedged sink rather than letting it hold an in-flight slot" do
      start_emitter!(
        sinks: [
          {:wedged, {Kepler.WedgedSink, notify: self()}},
          forwarding_sink(self(), :good)
        ],
        buffer: [delivery_timeout: 150]
      )

      Emitter.emit(event())

      assert_receive {:wedged, _event}, 500
      assert_receive {:delivered, _event}, 500

      assert Emitter.drain(2_000) == :ok
      assert Emitter.stats().in_flight == 0
    end

    test "routes an event only to the sinks it named" do
      test = self()

      start_emitter!(
        sinks: [
          ops: {Kepler.Sink.Callback, handler: &send(test, {:ops, &1})},
          siem: {Kepler.Sink.Callback, handler: &send(test, {:siem, &1})}
        ]
      )

      Emitter.emit(event(:security), [:siem])

      assert_receive {:siem, %Event{watch: :security}}, 500
      refute_receive {:ops, _event}, 100
    end
  end

  describe "back pressure" do
    test "runs at most max_in_flight deliveries at once" do
      start_emitter!(sinks: [blocking_sink(self())], buffer: [max_in_flight: 2])

      for _i <- 1..5, do: Emitter.emit(event())

      assert_receive {:started, _a}
      assert_receive {:started, _b}
      refute_receive {:started, _c}, 100

      assert Emitter.stats().in_flight == 2
    end

    test "drops the oldest queued events once the buffer is full" do
      start_emitter!(
        sinks: [blocking_sink(self())],
        buffer: [max_in_flight: 1, max_size: 2, drop: :oldest]
      )

      Emitter.emit(event(:in_flight))
      assert_receive {:started, %Event{watch: :in_flight}}

      for name <- [:first, :second, :third, :fourth], do: Emitter.emit(event(name))

      stats = Emitter.stats()
      assert stats.queued == 2
      assert stats.dropped == 2

      send_release()
      assert_receive {:started, %Event{watch: :third}}, 500
    end

    test "drops the newest queued events when asked to" do
      start_emitter!(
        sinks: [blocking_sink(self())],
        buffer: [max_in_flight: 1, max_size: 1, drop: :newest]
      )

      Emitter.emit(event(:in_flight))
      assert_receive {:started, %Event{watch: :in_flight}}

      for name <- [:first, :second, :third], do: Emitter.emit(event(name))

      assert Emitter.stats().dropped == 2

      send_release()
      assert_receive {:started, %Event{watch: :first}}, 500
    end

    test "reports drops as telemetry so the host can watch the watcher" do
      :telemetry.attach(
        "drop-test",
        [:kepler, :event, :dropped],
        fn _e, measurements, metadata, pid -> send(pid, {:dropped, measurements, metadata}) end,
        self()
      )

      on_exit(fn -> :telemetry.detach("drop-test") end)

      start_emitter!(
        sinks: [blocking_sink(self())],
        buffer: [max_in_flight: 1, max_size: 1]
      )

      Emitter.emit(event(:in_flight))
      assert_receive {:started, _event}
      Emitter.emit(event(:a))
      Emitter.emit(event(:b))

      assert_receive {:dropped, %{count: 1}, %{watch: :a, reason: :queue_full}}
    end
  end

  describe "with no sinks" do
    test "discards rather than queueing behind a configuration mistake" do
      start_emitter!(sinks: [])

      for _i <- 1..10, do: Emitter.emit(event())

      stats = Emitter.stats()
      assert stats.queued == 0
      assert stats.dropped == 0
    end
  end

  describe "recent/1" do
    test "keeps a bounded ring of what was emitted, newest last" do
      start_emitter!(sinks: [forwarding_sink(self())])

      for name <- [:a, :b, :c], do: Emitter.emit(event(name))
      assert Emitter.drain() == :ok

      assert Enum.map(Emitter.recent(10), & &1.watch) == [:a, :b, :c]
      assert Enum.map(Emitter.recent(2), & &1.watch) == [:b, :c]
    end

    test "includes events that were dropped before delivery" do
      start_emitter!(sinks: [blocking_sink(self())], buffer: [max_in_flight: 1, max_size: 1])

      for name <- [:a, :b, :c], do: Emitter.emit(event(name))

      assert Enum.map(Emitter.recent(10), & &1.watch) == [:a, :b, :c]
    end
  end

  describe "drain/1" do
    test "returns once the queue and in-flight set are empty" do
      start_emitter!(sinks: [forwarding_sink(self())])

      for _i <- 1..20, do: Emitter.emit(event())
      assert Emitter.drain() == :ok

      assert Emitter.stats() |> Map.take([:queued, :in_flight]) == %{queued: 0, in_flight: 0}
    end

    test "times out rather than blocking forever on a wedged sink" do
      start_emitter!(sinks: [blocking_sink(self())])

      Emitter.emit(event())
      assert_receive {:started, _event}

      assert Emitter.drain(100) == {:error, :timeout}
      send_release()
    end
  end

  describe "startup" do
    test "refuses to start with a sink that cannot initialise" do
      start_supervised!({Task.Supervisor, name: Kepler.TaskSupervisor})

      assert {:error, {{:sink_error, message}, _spec}} =
               start_supervised(
                 {Emitter,
                  sinks: [hook: {Kepler.Sink.Webhook, url: "nope"}],
                  buffer: %{
                    max_size: 10,
                    max_in_flight: 1,
                    delivery_timeout: 15_000,
                    drop: :oldest
                  }}
               )

      assert message =~ "Kepler.Sink.Webhook"
    end
  end

  defp send_release do
    Kepler.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.each(&send(&1, :release))
  end
end
