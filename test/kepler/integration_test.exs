defmodule Kepler.IntegrationTest do
  use Kepler.Case, async: false

  alias Kepler.Event

  @event [:kepler_test, :call]

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :calls do
      source(telemetry: [:kepler_test, :call])
      measure(:count)
      fire(when: value >= 3)
    end

    watch :throughput do
      source(telemetry: [:kepler_test, :call])
      measure(:rate)
      fire(when: value > 1_000)
    end

    watch :latency do
      source(telemetry: [:kepler_test, :call])
      measure(:duration, percentile: 99, unit: {:native, :millisecond})
      fire(when: value > 100)
    end

    watch :mean_latency do
      source(telemetry: [:kepler_test, :call])
      measure(:duration, :average, unit: {:native, :millisecond})
      fire(when: value > 100)
    end

    watch :errors do
      source(telemetry: [:kepler_test, :call])
      filter(metadata.status == :error)
      measure(:count)
      recent(size: 5, keys: [:status, :request_id])
      meta(team: "payments")
      severity(:error)
      fire(when: value > 0, resolve: true)
    end

    watch :backlog do
      source(process: KeplerTest.Worker)
      measure(:message_queue_len)
      fire(when: value > 2)
    end

    watch :worker_down do
      source(process: KeplerTest.Worker)
      measure(:alive)
      fire(when: value == 0)
    end

    watch :memory do
      source(vm: :memory)
      measure(:total)
    end

    watch :degraded do
      source(vm: :memory)
      measure(:total)
      fire(when: calls and errors and watch(:memory) > 0)
    end
  end

  setup do
    start_stuck_process!(KeplerTest.Worker)
    start_kepler!(watches: Watches)
    :ok
  end

  defp emit(count, opts \\ []) do
    duration =
      opts
      |> Keyword.get(:duration_ms, 1)
      |> System.convert_time_unit(:millisecond, :native)

    metadata = %{status: Keyword.get(opts, :status, :ok), request_id: "req-1"}

    for _i <- 1..count, do: :telemetry.execute(@event, %{duration: duration}, metadata)
  end

  defp fired(name, timeout \\ 500) do
    assert_receive {:kepler_event, %Event{watch: ^name} = event}, timeout
    event
  end

  defp refute_fired(name) do
    refute_receive {:kepler_event, %Event{watch: ^name}}, 100
  end

  describe "telemetry counting" do
    test "fires once the counted events cross the threshold" do
      emit(3)
      Kepler.tick()

      event = fired(:calls)
      assert event.state == :firing
      assert event.context.measurement.value == 3
    end

    test "stays quiet below the threshold" do
      emit(2)
      Kepler.tick()

      refute_fired(:calls)
    end

    test "counts only what happened in the tick window" do
      emit(3)
      Kepler.tick()
      fired(:calls)

      # A second tick with no traffic sees zero, not the running total.
      Kepler.tick()
      assert Kepler.status().watches |> Enum.find(&(&1.name == :calls)) |> Map.fetch!(:value) == 0
    end

    test "does not re-notify while the condition keeps holding" do
      emit(5)
      Kepler.tick()
      fired(:calls)

      emit(5)
      Kepler.tick()
      refute_fired(:calls)
    end
  end

  describe "rates" do
    test "report throughput per second rather than a per-tick count" do
      emit(4)
      Kepler.tick()

      event = fired(:throughput)
      assert event.context.measurement.aggregate == "rate"
      # The manual tick closes a very short window, so four events is a high
      # rate. What matters is that the aggregate is per-second, not per-tick.
      assert event.context.measurement.value > 4
    end

    test "stay quiet when throughput is below the threshold" do
      Kepler.tick()

      refute_fired(:throughput)
    end
  end

  describe "percentiles and units" do
    test "converts native durations before comparing" do
      emit(20, duration_ms: 250)
      Kepler.tick()

      event = fired(:latency)
      assert event.context.measurement.value >= 250
      assert event.context.measurement.unit == :millisecond
      assert event.context.measurement.aggregate == "p99"
    end

    test "leaves the watch alone when the durations are below the threshold" do
      emit(20, duration_ms: 5)
      Kepler.tick()

      refute_fired(:latency)
    end

    test "averages independently of the percentile on the same event" do
      emit(10, duration_ms: 300)
      Kepler.tick()

      event = fired(:mean_latency)
      assert_in_delta event.context.measurement.value, 300, 1
    end

    test "holds state rather than reporting zero when nothing was observed" do
      Kepler.tick()

      refute_fired(:latency)

      assert Kepler.status().watches |> Enum.find(&(&1.name == :latency)) |> Map.fetch!(:state) ==
               :idle
    end
  end

  describe "filters" do
    test "count only matching events" do
      emit(5, status: :ok)
      Kepler.tick()

      refute_fired(:errors)
    end

    test "fire when a matching event arrives" do
      emit(5, status: :ok)
      emit(1, status: :error)
      Kepler.tick()

      assert fired(:errors).context.measurement.value == 1
    end
  end

  describe "context" do
    test "attaches the captured events, with only the declared metadata keys" do
      emit(2, status: :error)
      Kepler.tick()

      event = fired(:errors)

      assert length(event.context.recent) == 2
      assert [%{metadata: metadata} | _rest] = event.context.recent
      assert Map.keys(metadata) |> Enum.sort() == [:request_id, :status]
    end

    test "is capped at the declared size" do
      emit(20, status: :error)
      Kepler.tick()

      assert length(fired(:errors).context.recent) == 5
    end
  end

  describe "static metadata" do
    test "rides along on every event, for the consumer to route on" do
      emit(1, status: :error)
      Kepler.tick()

      assert fired(:errors).context.meta == %{team: "payments"}
    end
  end

  describe "resolution" do
    test "emits a resolved event when the condition clears" do
      emit(1, status: :error)
      Kepler.tick()
      assert fired(:errors).state == :firing

      Kepler.tick()
      assert fired(:errors).state == :resolved
    end

    test "is not emitted for watches that did not ask for it" do
      emit(3)
      Kepler.tick()
      fired(:calls)

      Kepler.tick()
      refute_fired(:calls)
    end
  end

  describe "process sources" do
    test "read a live process's mailbox" do
      for _i <- 1..5, do: send(KeplerTest.Worker, :backlog)
      Kepler.tick()

      assert fired(:backlog).context.measurement.value == 5
    end

    test "report a stopped process as not alive" do
      Kepler.tick()
      refute_fired(:worker_down)

      KeplerTest.Worker |> Process.whereis() |> Process.exit(:kill)
      Process.sleep(20)
      Kepler.tick()

      assert fired(:worker_down).context.measurement.value == 0
    end
  end

  describe "composite conditions" do
    test "fire only when every part holds on the same tick" do
      emit(3, status: :ok)
      Kepler.tick()
      fired(:calls)
      refute_fired(:degraded)
    end

    test "fire when all of them do" do
      emit(3, status: :error)
      Kepler.tick()

      assert fired(:degraded).state == :firing
    end
  end

  describe "measurement-only watches" do
    test "produce a value without ever firing" do
      Kepler.tick()

      memory = Enum.find(Kepler.status().watches, &(&1.name == :memory))

      assert memory.value > 0
      assert memory.state == :idle
      refute_fired(:memory)
    end
  end

  describe "introspection" do
    test "status reports the tick, the budget, and every watch" do
      Kepler.tick()
      status = Kepler.status()

      assert status.ticks == 1
      assert status.configured_tick_ms == 60_000
      assert status.budget.level == 0
      assert status.budget.share >= 0.0
      assert length(status.watches) == 9
      assert status.emitter.dropped == 0
    end

    test "watches/0 returns the compiled declarations in dependency order" do
      names = Enum.map(Kepler.watches(), & &1.name)

      assert Enum.find_index(names, &(&1 == :degraded)) > Enum.find_index(names, &(&1 == :calls))
    end

    test "recent/1 keeps the events that were emitted" do
      emit(3)
      Kepler.tick()
      fired(:calls)
      assert Kepler.drain() == :ok

      assert Enum.any?(Kepler.recent(10), &(&1.watch == :calls))
    end
  end
end
