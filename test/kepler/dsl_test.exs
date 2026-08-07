defmodule Kepler.DSLTest do
  use ExUnit.Case, async: true

  alias Kepler.Context
  alias Kepler.Watch

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :checkout_latency do
      source(telemetry: [:my_app, :checkout, :stop])
      measure(:duration, percentile: 99, unit: {:native, :millisecond})
      fire(when: value > 2_000, sustained: :timer.seconds(30))
    end

    watch :export_backlog do
      source(process: MyApp.ExportWorker)
      measure(:message_queue_len)
      fire(when: value > 10_000, cooldown: :timer.minutes(5))
    end

    watch :long_gc do
      source(system_monitor: {:long_gc, 500})
      fire(immediately)
    end

    watch :checkout_errors do
      source(telemetry: [:my_app, :checkout, :stop])
      filter(metadata.status == :error)
      enrich([:user_id, :path])
      measure(:count)
      meta(team: "payments", runbook: "https://example.test/runbook")
      severity(:critical)
      sink(:siem, guarantee: :at_least_once)
      sink(:ops)
      fire(when: rate > 5, resolve: true)
    end

    watch :memory_pressure do
      source(vm: :memory)
      measure(:total)
      recent(10)
    end

    watch :process_crash do
      source(crash_report: :any)
      enrich([:stacktrace, :process_state, :request_context])
      severity(:error)
      fire(immediately, cooldown: 60_000)
    end

    watch :child_terminated do
      source(supervisor_report: :child_terminated)
      enrich([:supervisor, :child_id, :reason])
      fire(immediately)
    end
  end

  defp fetch(name) do
    Enum.find(Watches.__kepler_watches__(), &(&1.name == name))
  end

  describe "declaration" do
    test "exposes every declared watch" do
      names = Enum.map(Watches.__kepler_watches__(), & &1.name)

      assert Enum.sort(names) == [
               :checkout_errors,
               :checkout_latency,
               :child_terminated,
               :export_backlog,
               :long_gc,
               :memory_pressure,
               :process_crash
             ]
    end

    test "captures a telemetry source and its measurement" do
      watch = fetch(:checkout_latency)

      assert %Watch{source: {:telemetry, [:my_app, :checkout, :stop]}} = watch
      assert watch.measure == %{key: :duration, aggregate: {:percentile, 99}}
      assert watch.unit == {:native, :millisecond}
      assert watch.sustained == 30_000
      assert watch.cooldown == 0
    end

    test "captures a process source" do
      watch = fetch(:export_backlog)

      assert watch.source == {:process, MyApp.ExportWorker}
      assert watch.measure == %{key: :message_queue_len, aggregate: :gauge}
      assert watch.cooldown == 300_000
    end

    test "captures a system monitor source" do
      watch = fetch(:long_gc)

      assert watch.source == {:system_monitor, {:long_gc, 500}}
      assert watch.condition == nil
      assert watch.immediate == true
    end

    test "captures static metadata for the payload" do
      assert fetch(:checkout_errors).meta == %{
               team: "payments",
               runbook: "https://example.test/runbook"
             }
    end

    test "captures resolve and recent options" do
      assert fetch(:checkout_errors).notify_resolved == true
      assert fetch(:memory_pressure).recent == %{size: 10, keys: :all}
    end

    test "defaults severity to :warning and takes what is declared" do
      assert fetch(:checkout_latency).severity == :warning
      assert fetch(:checkout_errors).severity == :critical
      assert fetch(:process_crash).severity == :error
    end

    test "routes to every sink unless the watch names some" do
      assert fetch(:checkout_latency).sinks == :all
      assert fetch(:checkout_errors).sinks == [:siem, :ops]
    end

    test "records the guarantee each named sink was asked for" do
      assert fetch(:checkout_errors).guarantees == %{siem: :at_least_once, ops: :best_effort}
    end

    test "captures enrichment fields" do
      assert fetch(:checkout_errors).enrich == [:user_id, :path]
      assert fetch(:process_crash).enrich == [:stacktrace, :process_state, :request_context]
      assert fetch(:checkout_latency).enrich == []
    end

    test "captures report sources, which fire immediately and measure nothing" do
      crash = fetch(:process_crash)

      assert crash.source == {:crash_report, :any}
      assert crash.measure == nil
      assert crash.immediate == true
      assert crash.cooldown == 60_000

      assert fetch(:child_terminated).source == {:supervisor_report, :child_terminated}
    end

    test "a watch with no fire clause is measurement-only" do
      watch = fetch(:memory_pressure)

      assert watch.condition == nil
      assert watch.immediate == false
    end

    test "assigns a cost tier from the source" do
      assert fetch(:long_gc).tier == 0
      assert fetch(:process_crash).tier == 0
      assert fetch(:child_terminated).tier == 0
      assert fetch(:checkout_latency).tier == 1
      assert fetch(:export_backlog).tier == 2
      assert fetch(:memory_pressure).tier == 2
    end

    test "keeps the condition source text for the event payload" do
      assert fetch(:checkout_latency).condition_source == "value > 2000"
    end
  end

  describe "compiled conditions" do
    test "evaluate against a context" do
      %Watch{condition: {mod, fun}} = fetch(:checkout_latency)

      assert apply(mod, fun, [context(value: 2_001)])
      refute apply(mod, fun, [context(value: 2_000)])
    end

    test "expose rate as change per second" do
      %Watch{condition: {mod, fun}} = fetch(:checkout_errors)

      assert apply(mod, fun, [context(value: 12, prev: 2, rate: 10.0)])
      refute apply(mod, fun, [context(value: 4, prev: 2, rate: 2.0)])
    end
  end

  describe "compiled filters" do
    test "run against the emitted measurements and metadata" do
      %Watch{filter: {mod, fun}} = fetch(:checkout_errors)

      assert apply(mod, fun, [%{}, %{status: :error}])
      refute apply(mod, fun, [%{}, %{status: :ok}])
    end

    test "are absent when not declared" do
      assert fetch(:checkout_latency).filter == nil
    end
  end

  defmodule Composite do
    @moduledoc false
    use Kepler

    watch :backlog do
      source(process: MyApp.Worker)
      measure(:message_queue_len)
      fire(when: delta > 0)
    end

    watch :p99 do
      source(telemetry: [:my_app, :call, :stop])
      measure(:duration, percentile: 99)
      fire(when: delta > 0)
    end

    watch :degrading do
      source(vm: :memory)
      measure(:total)
      fire(when: backlog and p99 and watch(:backlog) > 100)
    end
  end

  describe "composite conditions" do
    test "record the watches they depend on" do
      degrading = Enum.find(Composite.__kepler_watches__(), &(&1.name == :degrading))

      assert Enum.sort(degrading.deps) == [:backlog, :p99]
    end

    test "are ordered after their dependencies" do
      names = Enum.map(Composite.__kepler_watches__(), & &1.name)

      assert Enum.find_index(names, &(&1 == :degrading)) >
               Enum.find_index(names, &(&1 == :backlog))
    end

    test "read dependency results from the context" do
      %Watch{condition: {mod, fun}} =
        Enum.find(Composite.__kepler_watches__(), &(&1.name == :degrading))

      ctx =
        context(
          value: 1,
          conditions: %{backlog: true, p99: true},
          values: %{backlog: 200}
        )

      assert apply(mod, fun, [ctx])

      refute apply(mod, fun, [%{ctx | conditions: %{backlog: true, p99: false}}])
      refute apply(mod, fun, [%{ctx | values: %{backlog: 5}}])
    end
  end

  describe "compile-time errors" do
    test "rejects a watch with no source" do
      assert_raise Kepler.CompileError, ~r/watch :orphan.*no source/s, fn ->
        compile(:CE1, """
        watch :orphan do
          measure :count
        end
        """)
      end
    end

    test "rejects a duplicate watch name" do
      assert_raise Kepler.CompileError, ~r/:dupe is declared twice/, fn ->
        compile(:CE2, """
        watch :dupe do
          source vm: :memory
          measure :total
        end

        watch :dupe do
          source vm: :memory
          measure :total
        end
        """)
      end
    end

    test "rejects an unknown identifier in a condition" do
      assert_raise Kepler.CompileError, ~r/unknown identifier `bogus`/, fn ->
        compile(:CE3, """
        watch :a do
          source vm: :memory
          measure :total
          fire when: bogus > 1
        end
        """)
      end
    end

    test "suggests the value helper when referencing a measurement-only watch" do
      assert_raise Kepler.CompileError, ~r/watch\(:silent\)/, fn ->
        compile(:CE4, """
        watch :silent do
          source vm: :memory
          measure :total
        end

        watch :b do
          source vm: :memory
          measure :total
          fire when: silent
        end
        """)
      end
    end

    test "rejects a cycle between conditions" do
      assert_raise Kepler.CompileError, ~r/cycle/, fn ->
        compile(:CE5, """
        watch :a do
          source vm: :memory
          measure :total
          fire when: b
        end

        watch :b do
          source vm: :memory
          measure :total
          fire when: a
        end
        """)
      end
    end

    test "rejects a reference to an undeclared watch" do
      assert_raise Kepler.CompileError, ~r/unknown identifier `nope`/, fn ->
        compile(:CE6, """
        watch :a do
          source vm: :memory
          measure :total
          fire when: watch(:nope) > 1
        end
        """)
      end
    end

    test "rejects an unknown aggregate" do
      assert_raise Kepler.CompileError, ~r/unknown aggregate/, fn ->
        compile(:CE7, """
        watch :a do
          source telemetry: [:a, :b]
          measure :duration, :median
        end
        """)
      end
    end

    test "rejects a percentile outside 0..100" do
      assert_raise Kepler.CompileError, ~r/percentile/, fn ->
        compile(:CE8, """
        watch :a do
          source telemetry: [:a, :b]
          measure :duration, percentile: 150
        end
        """)
      end
    end

    test "rejects a telemetry watch with no measurement" do
      assert_raise Kepler.CompileError, ~r/needs a `measure`/, fn ->
        compile(:CE9, """
        watch :a do
          source telemetry: [:a, :b]
          fire when: value > 1
        end
        """)
      end
    end

    test "rejects `fire immediately` on a source that has no events" do
      assert_raise Kepler.CompileError, ~r/immediately/, fn ->
        compile(:CE10, """
        watch :a do
          source vm: :memory
          measure :total
          fire immediately
        end
        """)
      end
    end

    test "rejects a condition on a system monitor watch" do
      assert_raise Kepler.CompileError, ~r/system monitor/, fn ->
        compile(:CE11, """
        watch :a do
          source system_monitor: {:long_gc, 500}
          fire when: value > 1
        end
        """)
      end
    end

    test "rejects an unknown process measurement" do
      assert_raise Kepler.CompileError, ~r/unknown measurement/, fn ->
        compile(:CE12, """
        watch :a do
          source process: Some.Worker
          measure :vibes
        end
        """)
      end
    end

    test "rejects an unknown severity" do
      assert_raise Kepler.CompileError, ~r/unknown severity/, fn ->
        compile(:CE14, """
        watch :a do
          source vm: :memory
          measure :total
          severity :apocalyptic
        end
        """)
      end
    end

    test "rejects options `sink` does not take, rather than ignoring them" do
      assert_raise Kepler.CompileError, ~r/only takes `guarantee:`/, fn ->
        compile(:CE21, """
        watch :a do
          source crash_report: :any
          sink :ops, cooldown: 60_000
          fire immediately
        end
        """)
      end
    end

    test "rejects an unknown delivery guarantee" do
      assert_raise Kepler.CompileError, ~r/unknown guarantee/, fn ->
        compile(:CE15, """
        watch :a do
          source vm: :memory
          measure :total
          sink :ops, guarantee: :exactly_once
        end
        """)
      end
    end

    test "rejects enrichment a report cannot supply" do
      assert_raise Kepler.CompileError, ~r/cannot enrich with :vibes/, fn ->
        compile(:CE16, """
        watch :a do
          source crash_report: :any
          enrich [:stacktrace, :vibes]
          fire immediately
        end
        """)
      end
    end

    test "rejects enrichment on a sampled source" do
      assert_raise Kepler.CompileError, ~r/nothing to enrich it from/, fn ->
        compile(:CE17, """
        watch :a do
          source vm: :memory
          measure :total
          enrich [:total]
        end
        """)
      end
    end

    test "rejects a measure on a report source" do
      assert_raise Kepler.CompileError, ~r/reports occurrences rather than a number/, fn ->
        compile(:CE18, """
        watch :a do
          source crash_report: :any
          measure :count
          fire immediately
        end
        """)
      end
    end

    test "rejects a condition on a report source" do
      assert_raise Kepler.CompileError, ~r/either happens or does not/, fn ->
        compile(:CE19, """
        watch :a do
          source supervisor_report: :child_terminated
          fire when: value > 1
        end
        """)
      end
    end

    test "rejects an unknown report kind" do
      assert_raise Kepler.CompileError, ~r/unknown crash report/, fn ->
        compile(:CE20, """
        watch :a do
          source crash_report: :some_of_them
          fire immediately
        end
        """)
      end
    end

    test "rejects two sources on one watch" do
      assert_raise Kepler.CompileError, ~r/one source/, fn ->
        compile(:CE13, """
        watch :a do
          source vm: :memory
          source process: Some.Worker
          measure :total
        end
        """)
      end
    end
  end

  defp context(fields) do
    struct!(
      %Context{
        watch: :test,
        value: 0,
        prev: 0,
        delta: 0,
        rate: 0.0,
        window_ms: 1_000,
        values: %{},
        conditions: %{},
        firing: MapSet.new()
      },
      fields
    )
  end

  defp compile(name, body) do
    Code.compile_string("""
    defmodule Kepler.DSLTest.#{name} do
      use Kepler
      #{body}
    end
    """)
  end
end
