defmodule Kepler.Poller do
  @moduledoc """
  The single process that turns counters into conditions.

  This is the architectural trick, and it is the whole reason Kepler is cheap
  enough to leave on: **event volume and evaluation volume are decoupled**.
  Telemetry handlers increment counters and nothing else, however many events
  arrive. Once per tick, this process reads every counter, samples every
  declared gauge, and evaluates every condition in one pass.

  A hundred thousand events per second costs a hundred thousand atomic
  increments plus one pass per second. Adding a watch adds work to the pass,
  not to your request path.

  ## What one tick does

  1. Read every telemetry counter and difference it against the last read.
  2. Sample tier 2 sources, one call per process and one per VM group.
  3. Evaluate conditions in dependency order, so a composite condition sees
     current-tick results from everything it reads.
  4. Advance each watch's `Kepler.Trigger`, applying `sustained:` and
     `cooldown:`.
  5. Hand any resulting events to `Kepler.Emitter` and record what the pass
     cost in `Kepler.Budget`.

  A source with nothing to report yields `:no_data`, and a watch with no data
  is not evaluated at all — its trigger holds. That is deliberate: feeding a
  condition a zero it did not observe is how a quiet period turns into a false
  resolution.
  """

  use GenServer

  alias Kepler.Budget
  alias Kepler.Context
  alias Kepler.Emitter
  alias Kepler.Event
  alias Kepler.Registry
  alias Kepler.RingBuffer
  alias Kepler.Source
  alias Kepler.Trigger
  alias Kepler.Watch

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc false
  @spec tick() :: :ok
  def tick, do: GenServer.call(__MODULE__, :tick)

  @doc false
  @spec status() :: map()
  def status, do: GenServer.call(__MODULE__, :status)

  @doc false
  @spec watches() :: [Watch.t()]
  def watches, do: GenServer.call(__MODULE__, :watches)

  @doc """
  Reports a discrete occurrence — a system monitor trip, a crash report.

  Discrete sources bypass the counter path entirely: there is no number to fold
  and nothing to wait for a tick to notice. They still go through the same
  `cooldown:` gate and the same bounded, non-blocking egress as everything else.
  """
  @spec occurred(atom(), map()) :: :ok
  def occurred(name, reading), do: GenServer.cast(__MODULE__, {:occurred, name, reading})

  @impl GenServer
  def init(opts) do
    config = Keyword.fetch!(opts, :config)
    specs = Registry.specs()

    state = %{
      config: config,
      watches: specs.watches,
      by_name: Map.new(specs.watches, &{&1.name, &1}),
      counters: specs.counters,
      rings: specs.rings,
      enrichers: specs.enrichers,
      conditions: specs.conditions,
      snapshots: %{},
      values: %{},
      triggers: Map.new(specs.watches, &{&1.name, Trigger.new()}),
      firing: MapSet.new(),
      occurred_at: %{},
      vm: Source.VM.initial_state(),
      budget: Budget.new(config.budget),
      ticks: 0,
      last_tick_at: System.monotonic_time(:millisecond)
    }

    {:ok, schedule(state)}
  end

  @impl GenServer
  def handle_call(:tick, _from, state), do: {:reply, :ok, run_tick(state)}
  def handle_call(:watches, _from, state), do: {:reply, state.watches, state}
  def handle_call(:status, _from, state), do: {:reply, report(state), state}

  @impl GenServer
  def handle_cast({:occurred, name, reading}, state) do
    {:noreply, fire_occurrence(state, Map.get(state.by_name, name), reading)}
  end

  @impl GenServer
  def handle_info(:tick, state), do: {:noreply, state |> run_tick() |> schedule()}
  def handle_info(_message, state), do: {:noreply, state}

  # -- the tick ----------------------------------------------------------

  defp run_tick(state) do
    started = System.monotonic_time(:microsecond)
    now = System.monotonic_time(:millisecond)
    window_ms = max(now - state.last_tick_at, 1)

    {values, state} = sample(state, window_ms)
    capture_gauges(state, values)

    {conditions, contexts} = evaluate(state, values, window_ms)
    {events, triggers, firing} = advance(state, conditions, contexts, now)

    duration_us = System.monotonic_time(:microsecond) - started
    budget = Budget.observe(state.budget, duration_us, window_ms * 1_000, reductions())

    Enum.each(events, fn {event, sinks} -> Emitter.emit(event, sinks) end)
    report_tick(state, duration_us, events, budget)

    %{
      state
      | values: values,
        triggers: triggers,
        firing: firing,
        last_tick_at: now,
        ticks: state.ticks + 1,
        budget: budget
    }
  end

  defp schedule(%{watches: []} = state), do: state

  defp schedule(state) do
    Process.send_after(self(), :tick, Budget.interval(state.budget, state.config.tick))
    state
  end

  # -- sampling ----------------------------------------------------------

  defp sample(state, window_ms) do
    {telemetry, snapshots} = sample_telemetry(state, window_ms)
    {tier_two, state} = sample_tier_two(state)

    {Map.merge(telemetry, tier_two), %{state | snapshots: snapshots}}
  end

  defp sample_telemetry(state, window_ms) do
    state.watches
    |> Enum.filter(&match?({:telemetry, _event}, &1.source))
    |> Enum.reduce({%{}, state.snapshots}, fn watch, {values, snapshots} ->
      {value, snapshot} =
        Source.Telemetry.sample(
          watch,
          state.counters[watch.name],
          snapshots[watch.name],
          window_ms
        )

      {Map.put(values, watch.name, value), Map.put(snapshots, watch.name, snapshot)}
    end)
  end

  defp sample_tier_two(state) do
    if Budget.sample_tier_two?(state.budget, state.ticks) do
      {vm_values, vm} = Source.VM.sample(by_source(state, :vm), state.vm)
      process_values = Source.Process.sample(by_source(state, :process))

      {Map.merge(process_values, vm_values), %{state | vm: vm}}
    else
      {%{}, state}
    end
  end

  defp by_source(state, kind) do
    Enum.filter(state.watches, fn %Watch{source: source} -> elem(source, 0) == kind end)
  end

  # Telemetry watches capture context on the hot path, as events arrive. Gauges
  # have no such moment, so their context is the sequence of tick samples.
  defp capture_gauges(state, values) do
    Enum.each(state.rings, fn {name, ring} ->
      watch = Map.fetch!(state.by_name, name)
      value = Map.get(values, name, :no_data)

      if not match?({:telemetry, _event}, watch.source) and value != :no_data do
        RingBuffer.push(ring, %{value: value, at: System.system_time(:millisecond)})
      end
    end)
  end

  # -- evaluation --------------------------------------------------------

  defp evaluate(state, values, window_ms) do
    Enum.reduce(state.watches, {%{}, %{}}, &evaluate_one(&1, state, values, window_ms, &2))
  end

  defp evaluate_one(%Watch{condition: nil}, _state, _values, _window_ms, acc), do: acc

  defp evaluate_one(watch, state, values, window_ms, {conditions, contexts} = acc) do
    case build_context(watch, state, values, conditions, window_ms) do
      nil ->
        acc

      context ->
        condition = Map.fetch!(state.conditions, watch.name)

        {Map.put(conditions, watch.name, !!condition.(context)),
         Map.put(contexts, watch.name, context)}
    end
  end

  defp build_context(watch, state, values, conditions, window_ms) do
    value = Map.get(values, watch.name, :no_data)

    if evaluable?(watch, value, values, conditions) do
      previous = previous_value(state, watch.name, value)
      delta = value - previous

      %Context{
        watch: watch.name,
        value: value,
        prev: previous,
        delta: delta,
        rate: delta * 1_000 / window_ms,
        window_ms: window_ms,
        values: values,
        conditions: conditions,
        firing: state.firing
      }
    end
  end

  defp evaluable?(_watch, :no_data, _values, _conditions), do: false

  defp evaluable?(watch, _value, values, conditions) do
    Enum.all?(watch.requires, &Map.has_key?(conditions, &1)) and
      Enum.all?(watch.reads, &(Map.get(values, &1, :no_data) != :no_data))
  end

  # The first tick has nothing to difference against, so a watch starts flat
  # rather than reporting a delta equal to its own first reading.
  defp previous_value(state, name, value) do
    case Map.get(state.values, name) do
      nil -> value
      :no_data -> value
      previous -> previous
    end
  end

  # -- firing ------------------------------------------------------------

  defp advance(state, conditions, contexts, now) do
    Enum.reduce(state.watches, {[], state.triggers, MapSet.new()}, fn watch, acc ->
      advance_one(watch, state, conditions, contexts, now, acc)
    end)
  end

  defp advance_one(watch, state, conditions, contexts, now, acc) do
    {events, triggers, firing} = acc
    trigger = Map.fetch!(triggers, watch.name)

    case Map.fetch(conditions, watch.name) do
      :error -> {events, triggers, mark_firing(firing, watch.name, trigger)}
      {:ok, met} -> step(watch, state, trigger, met, contexts[watch.name], now, acc)
    end
  end

  defp step(watch, state, trigger, met, context, now, {events, triggers, firing}) do
    {action, trigger} = Trigger.step(trigger, met, now, debounce(watch))

    {
      collect(action, watch, state, context, events),
      Map.put(triggers, watch.name, trigger),
      mark_firing(firing, watch.name, trigger)
    }
  end

  defp debounce(watch) do
    [
      sustained: watch.sustained,
      cooldown: watch.cooldown,
      notify_resolved: watch.notify_resolved
    ]
  end

  defp collect(:none, _watch, _state, _context, events), do: events

  defp collect(:fire, watch, state, context, events) do
    [{Event.new(watch, :firing, reading(watch, state, context)), watch.sinks} | events]
  end

  defp collect(:resolve, watch, state, context, events) do
    [{Event.new(watch, :resolved, reading(watch, state, context)), watch.sinks} | events]
  end

  defp mark_firing(firing, name, trigger) do
    if Trigger.firing?(trigger), do: MapSet.put(firing, name), else: firing
  end

  defp reading(watch, state, context) do
    %{
      value: context.value,
      prev: context.prev,
      delta: context.delta,
      rate: context.rate,
      window_ms: context.window_ms,
      recent: ring_contents(state, watch.name),
      enriched: enriched(state, watch),
      overhead: Budget.to_map(state.budget)
    }
  end

  defp ring_contents(state, name) do
    case Map.get(state.rings, name) do
      nil -> nil
      ring -> presence(RingBuffer.to_list(ring))
    end
  end

  # Telemetry enrichment is captured per event into a size-1 ring, so the
  # newest capture is the one that mattered when the watch fired.
  defp enriched(_state, %Watch{enrich: []}), do: nil

  defp enriched(state, watch) do
    case Map.get(state.enrichers, watch.name) do
      nil -> nil
      ring -> ring |> RingBuffer.take(1) |> List.first()
    end
  end

  defp presence([]), do: nil
  defp presence(list), do: list

  # -- discrete occurrences ----------------------------------------------

  defp fire_occurrence(state, nil, _reading), do: state

  defp fire_occurrence(state, watch, reading) do
    now = System.monotonic_time(:millisecond)
    last = Map.get(state.occurred_at, watch.name)

    if last && now - last < watch.cooldown do
      state
    else
      emit_occurrence(state, watch, reading)
      %{state | occurred_at: Map.put(state.occurred_at, watch.name, now)}
    end
  end

  defp emit_occurrence(state, watch, reading) do
    # Captured before the ring is read, so the occurrence that fired the watch
    # is part of the context it ships with.
    capture_occurrence(state, watch, reading)

    event =
      Event.new(
        watch,
        :firing,
        Map.merge(reading, %{
          recent: ring_contents(state, watch.name),
          overhead: Budget.to_map(state.budget)
        })
      )

    Emitter.emit(event, watch.sinks)
  end

  defp capture_occurrence(state, watch, reading) do
    case Map.get(state.rings, watch.name) do
      nil ->
        :ok

      ring ->
        entry =
          reading
          |> Map.take([:detail, :enriched])
          |> Map.put(:at, System.system_time(:millisecond))

        RingBuffer.push(ring, entry)
    end
  end

  # -- reporting ---------------------------------------------------------

  defp report(state) do
    %{
      watches: Enum.map(state.watches, &watch_report(&1, state)),
      tick_ms: Budget.interval(state.budget, state.config.tick),
      configured_tick_ms: state.config.tick,
      ticks: state.ticks,
      budget: Budget.to_map(state.budget),
      emitter: Emitter.stats()
    }
  end

  defp watch_report(watch, state) do
    trigger = Map.fetch!(state.triggers, watch.name)

    %{
      name: watch.name,
      tier: watch.tier,
      source: watch.source,
      state: trigger.state,
      value: Map.get(state.values, watch.name),
      last_fired_at: trigger.last_fired_at
    }
  end

  defp report_tick(state, duration_us, events, budget) do
    :telemetry.execute(
      [:kepler, :tick],
      %{duration_us: duration_us, watches: length(state.watches), events: length(events)},
      %{share: budget.share, level: budget.level}
    )
  end

  # Kepler's own processes, read with `Process.info/2` — exact, per-process, and
  # without the global side effect `:erlang.statistics(:reductions)` has.
  defp reductions do
    [self(), Process.whereis(Emitter), Process.whereis(Registry)]
    |> Enum.reduce(0, &add_reductions/2)
  end

  defp add_reductions(nil, total), do: total

  defp add_reductions(pid, total) do
    case Process.info(pid, :reductions) do
      {:reductions, count} -> total + count
      nil -> total
    end
  end
end
