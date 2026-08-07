defmodule Kepler.EventTest do
  use ExUnit.Case, async: true

  alias Kepler.Event
  alias Kepler.Watch

  defp watch(fields \\ []) do
    Watch.new(
      Keyword.merge(
        [
          name: :checkout_latency,
          source: {:telemetry, [:my_app, :checkout, :stop]},
          tier: 1,
          measure: %{key: :duration, aggregate: {:percentile, 99}},
          unit: {:native, :millisecond},
          condition_source: "value > 2000",
          severity: :critical,
          sustained: 30_000,
          meta: %{team: "payments"}
        ],
        fields
      )
    )
  end

  defp crash_watch(fields \\ []) do
    watch(
      Keyword.merge(
        [
          name: :process_crash,
          source: {:crash_report, :any},
          tier: 0,
          measure: nil,
          unit: nil,
          condition_source: nil,
          severity: :error,
          sustained: 0,
          meta: %{}
        ],
        fields
      )
    )
  end

  defp reading(fields \\ []) do
    Enum.into(fields, %{
      value: 2_431,
      prev: 1_980,
      delta: 451,
      rate: 451.0,
      window_ms: 1_000
    })
  end

  defp decode(iodata), do: iodata |> IO.iodata_to_binary() |> JSON.decode!()

  describe "the required core" do
    test "is fully populated whatever the source" do
      sampled = Event.new(watch(), :firing, reading())
      crash = Event.new(crash_watch(), :firing, %{detail: %{label: "proc_lib.crash"}})

      for event <- [sampled, crash] do
        assert is_binary(event.id) and byte_size(event.id) == 36
        assert event.node == node()
        assert is_atom(event.watch)
        assert %DateTime{} = event.timestamp
        assert event.severity in Watch.severities()
        assert event.state in [:firing, :resolved]
      end
    end

    test "assigns a unique, time-sortable id" do
      a = Event.new(watch(), :firing, reading())
      b = Event.new(watch(), :firing, reading())

      assert a.id != b.id
    end

    test "carries the watch's declared severity" do
      assert Event.new(watch(), :firing, reading()).severity == :critical
      assert Event.new(watch(severity: :info), :firing, reading()).severity == :info
    end

    test "reaches the wire as six fields plus context, and nothing else" do
      payload = watch() |> Event.new(:firing, reading()) |> Event.to_map()

      assert payload["schema"] == "kepler.event/1"
      assert payload["watch"] == "checkout_latency"
      assert payload["severity"] == "critical"
      assert payload["state"] == "firing"
      assert payload["node"] == Atom.to_string(node())
      assert payload["timestamp"] =~ ~r/^\d{4}-\d{2}-\d{2}T/
      assert is_map(payload["context"])

      assert payload |> Map.keys() |> Enum.sort() ==
               ~w(context id node schema severity state timestamp watch)
    end
  end

  describe "context" do
    test "describes the source, the condition, and the measurement" do
      context = watch() |> Event.new(:firing, reading()) |> Map.fetch!(:context)

      assert context.source == %{type: :telemetry, event: "my_app.checkout.stop"}
      assert context.tier == 1
      assert context.condition == "value > 2000"
      assert context.debounce == %{sustained_ms: 30_000, cooldown_ms: 0}

      assert context.measurement == %{
               key: :duration,
               aggregate: "p99",
               unit: :millisecond,
               value: 2_431,
               previous: 1_980,
               delta: 451,
               rate: 451.0,
               window_ms: 1_000
             }
    end

    test "omits keys that do not apply instead of nulling them" do
      context =
        crash_watch()
        |> Event.new(:firing, %{detail: %{label: "proc_lib.crash"}})
        |> Map.fetch!(:context)

      refute Map.has_key?(context, :measurement)
      refute Map.has_key?(context, :condition)
      refute Map.has_key?(context, :meta)
      refute Map.has_key?(context, :recent)
      refute Map.has_key?(context, :enriched)

      assert context.detail == %{label: "proc_lib.crash"}
    end

    test "a sampled watch carries no crash fields" do
      payload = watch() |> Event.new(:firing, reading()) |> Event.to_map()

      refute Map.has_key?(payload["context"], "detail")
      refute Map.has_key?(payload["context"], "enriched")
    end

    test "carries enrichment and recent observations when they were captured" do
      context =
        watch()
        |> Event.new(:firing, reading(enriched: %{user_id: 7}, recent: [%{status: :error}]))
        |> Map.fetch!(:context)

      assert context.enriched == %{user_id: 7}
      assert context.recent == [%{status: :error}]
    end

    test "always reports Kepler's version and overhead" do
      payload =
        watch()
        |> Event.new(:firing, reading(overhead: %{share: 0.003, level: 0}))
        |> Event.to_json()
        |> decode()

      assert payload["context"]["kepler"]["version"] =~ ~r/^\d+\.\d+/
      assert payload["context"]["kepler"]["share"] == 0.003
    end
  end

  describe "to_json/1" do
    test "round-trips" do
      payload = watch() |> Event.new(:firing, reading()) |> Event.to_json() |> decode()

      assert payload["watch"] == "checkout_latency"
      assert payload["context"]["measurement"]["value"] == 2_431
    end

    test "renders terms JSON cannot hold rather than failing to encode" do
      enriched = %{
        pid: self(),
        reason: {:badmatch, :nope},
        ref: make_ref(),
        stacktrace: [{Foo, :bar, 1, [file: ~c"foo.ex", line: 2]}]
      }

      rendered =
        watch()
        |> Event.new(:firing, reading(enriched: enriched))
        |> Event.to_json()
        |> decode()
        |> get_in(["context", "enriched"])

      assert rendered["pid"] =~ ~r/^#PID</
      assert rendered["reason"] == ["badmatch", "nope"]
      assert rendered["ref"] =~ ~r/^#Reference</
      assert is_list(rendered["stacktrace"])
    end

    test "renders an invalid binary rather than crashing the encoder" do
      payload =
        watch(meta: %{blob: <<0xFF, 0xFE>>})
        |> Event.new(:firing, reading())
        |> Event.to_json()
        |> decode()

      assert payload["context"]["meta"]["blob"] =~ "<<"
    end

    test "truncates deeply nested terms instead of emitting unbounded payloads" do
      deep = Enum.reduce(1..30, :bottom, fn _i, acc -> %{next: acc} end)

      json = watch(meta: %{deep: deep}) |> Event.new(:firing, reading()) |> Event.to_json()

      assert IO.iodata_to_binary(json) =~ "..."
    end

    test "turns keyword lists into objects, which is what was meant" do
      payload =
        crash_watch()
        |> Event.new(:firing, %{detail: [timeout: 612, heap_size: 4_000]})
        |> Event.to_json()
        |> decode()

      assert payload["context"]["detail"] == %{"timeout" => 612, "heap_size" => 4_000}
    end
  end
end
