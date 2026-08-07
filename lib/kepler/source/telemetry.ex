defmodule Kepler.Source.Telemetry do
  @moduledoc """
  Tier 1: telemetry events folded into lock-free counters.

  `handle/4` is the only Kepler code that runs on your processes. Telemetry
  handlers execute inline in whatever emitted the event, so a slow handler
  slows your checkout path directly. This one does an atomic increment and
  returns.

  | Aggregate | Hot-path cost |
  | --- | --- |
  | `:count`, `:rate` | one `:counters.add/3` |
  | `:sum` | one map lookup, one `:counters.add/3` |
  | `:average` | one map lookup, two `:counters.add/3` |
  | `percentile: n` | one map lookup, a handful of integer ops, one `:counters.add/3` |

  Adding `filter` costs one function call; adding `context` costs one ETS
  insert. Nothing here allocates otherwise, and nothing sends a message.

  Values that are missing or not numbers are skipped rather than raised on. A
  telemetry handler that raises is detached by `:telemetry` — permanently, and
  after logging on the host's process — so being strict here would mean one
  malformed event silently disabling a watch.
  """

  alias Kepler.Histogram
  alias Kepler.RingBuffer
  alias Kepler.Watch

  @typedoc "What to increment. Built once at install; never rebuilt at runtime."
  @type recorder ::
          {:count, :counters.counters_ref()}
          | {:sum | :average | :histogram, :counters.counters_ref(), atom(), tuple() | nil}

  @typedoc """
  One watch's hot-path work for a telemetry event.

  A watch with no filter and no captures compiles to `{:plain, recorder}`, so
  the common case is a two-element match before the increment. Anything else
  carries its optional work: the `recent` ring, and the size-1 ring holding the
  `enrich` fields of the latest event. Each of those costs one ETS write.
  """
  @type entry ::
          {:plain, recorder()}
          | {:full, recorder(), (map(), map() -> boolean()) | nil, RingBuffer.t() | nil,
             :all | [atom()], RingBuffer.t() | nil, [atom()]}

  @doc """
  The `:telemetry` handler. Runs on the emitting process.

  Several watches can share one event name, in which case they arrive here as
  one list and are folded in a single pass, so `:telemetry`'s own lookup
  happens once regardless of how many watches you declared.
  """
  @spec handle([atom()], map(), map(), [entry()]) :: :ok
  def handle(event_name, measurements, metadata, entries)

  def handle(_event, measurements, metadata, [entry]),
    do: apply_entry(entry, measurements, metadata)

  def handle(_event, measurements, metadata, entries) do
    fold(entries, measurements, metadata)
  end

  @doc """
  Builds the counters and hot-path entry for a telemetry watch.

  Returns `{counters_ref, entry}`. The ref is kept by `Kepler.Registry` for the
  poller to read on the tick; the entry is handed to `:telemetry` as handler
  config, so nothing has to be looked up when an event arrives.
  """
  @spec install(
          Watch.t(),
          (map(), map() -> boolean()) | nil,
          RingBuffer.t() | nil,
          RingBuffer.t() | nil
        ) :: {:counters.counters_ref(), entry()}
  def install(%Watch{} = watch, filter, ring, enricher) do
    ref = :counters.new(Watch.counter_slots(watch), [:write_concurrency])

    {ref, entry(watch, ref, filter, ring, enricher)}
  end

  # The shape a watch compiles to decides what its hot path costs, so the
  # no-extras case gets a shape that says so.
  defp entry(watch, ref, nil, nil, nil), do: {:plain, recorder(watch, ref)}

  defp entry(watch, ref, filter, ring, enricher) do
    keys = if watch.recent, do: watch.recent.keys, else: :all

    {:full, recorder(watch, ref), filter, ring, keys, enricher, watch.enrich}
  end

  @doc """
  Reads the counters and folds them into this tick's number.

  Counters only grow, so every aggregate is a difference against the previous
  read. Returns `{value, snapshot}`, where `value` is `:no_data` when nothing
  was observed and there is therefore no honest number to compare — the poller
  holds the watch's state rather than inventing a zero.
  """
  @spec sample(Watch.t(), :counters.counters_ref(), term(), pos_integer()) ::
          {number() | :no_data, term()}
  def sample(watch, ref, previous, window_ms)

  def sample(%Watch{measure: %{aggregate: :count}}, ref, previous, _window_ms) do
    current = :counters.get(ref, 1)
    {current - (previous || 0), current}
  end

  def sample(%Watch{measure: %{aggregate: :rate}}, ref, previous, window_ms) do
    current = :counters.get(ref, 1)
    {(current - (previous || 0)) * 1_000 / window_ms, current}
  end

  def sample(%Watch{measure: %{aggregate: :sum}}, ref, previous, _window_ms) do
    current = :counters.get(ref, 1)
    {current - (previous || 0), current}
  end

  def sample(%Watch{measure: %{aggregate: :average}}, ref, previous, _window_ms) do
    {previous_count, previous_sum} = previous || {0, 0}
    count = :counters.get(ref, 1)
    sum = :counters.get(ref, 2)
    observed = count - previous_count

    value = if observed == 0, do: :no_data, else: (sum - previous_sum) / observed

    {value, {count, sum}}
  end

  def sample(%Watch{measure: %{aggregate: {:percentile, p}}}, ref, previous, _window_ms) do
    current = Histogram.snapshot(ref)
    {counts, total} = Histogram.delta(current, previous || Histogram.zeros())

    value = if total == 0, do: :no_data, else: Histogram.percentile(counts, total, p)

    {value, current}
  end

  # -- hot path ----------------------------------------------------------

  defp fold([entry | rest], measurements, metadata) do
    apply_entry(entry, measurements, metadata)
    fold(rest, measurements, metadata)
  end

  defp fold([], _measurements, _metadata), do: :ok

  defp apply_entry({:plain, recorder}, measurements, _metadata) do
    record(recorder, measurements)
  end

  defp apply_entry(
         {:full, recorder, filter, ring, keys, enricher, fields},
         measurements,
         metadata
       ) do
    if passes?(filter, measurements, metadata) do
      record(recorder, measurements)
      capture(ring, keys, measurements, metadata)
      capture_enrichment(enricher, fields, metadata)
    end

    :ok
  end

  defp capture_enrichment(nil, _fields, _metadata), do: :ok

  defp capture_enrichment(ring, fields, metadata) do
    RingBuffer.push(ring, Map.take(metadata, fields))
  end

  defp passes?(nil, _measurements, _metadata), do: true
  defp passes?(filter, measurements, metadata), do: !!filter.(measurements, metadata)

  defp capture(nil, _keys, _measurements, _metadata), do: :ok

  defp capture(ring, :all, measurements, metadata) do
    RingBuffer.push(ring, %{measurements: measurements, metadata: metadata, at: timestamp()})
  end

  defp capture(ring, keys, measurements, metadata) do
    RingBuffer.push(ring, %{
      measurements: measurements,
      metadata: Map.take(metadata, keys),
      at: timestamp()
    })
  end

  defp record({:count, ref}, _measurements), do: :counters.add(ref, 1, 1)

  defp record({:sum, ref, key, unit}, measurements) do
    case read(measurements, key, unit) do
      nil -> :ok
      value -> :counters.add(ref, 1, trunc(value))
    end
  end

  defp record({:average, ref, key, unit}, measurements) do
    case read(measurements, key, unit) do
      nil ->
        :ok

      value ->
        :counters.add(ref, 1, 1)
        :counters.add(ref, 2, trunc(value))
    end
  end

  defp record({:histogram, ref, key, unit}, measurements) do
    case read(measurements, key, unit) do
      nil -> :ok
      value -> Histogram.record(ref, value)
    end
  end

  defp read(measurements, key, unit) do
    case measurements do
      %{^key => value} when is_number(value) -> convert(value, unit)
      _other -> nil
    end
  end

  defp convert(value, nil), do: value

  defp convert(value, {from, to}) do
    System.convert_time_unit(trunc(value), from, to)
  end

  defp timestamp, do: System.system_time(:millisecond)

  defp recorder(%Watch{measure: %{aggregate: aggregate, key: key}} = watch, ref) do
    case aggregate do
      :count -> {:count, ref}
      :rate -> {:count, ref}
      :sum -> {:sum, ref, key, watch.unit}
      :average -> {:average, ref, key, watch.unit}
      {:percentile, _p} -> {:histogram, ref, key, watch.unit}
    end
  end
end
