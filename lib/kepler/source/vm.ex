defmodule Kepler.Source.VM do
  @moduledoc """
  Tier 2: whole-node statistics, read on the tick.

  Three groups, each sampled at most once per tick no matter how many watches
  read from it.

  ## `vm: :memory`

  Everything `:erlang.memory/0` returns: `:total`, `:processes`,
  `:processes_used`, `:system`, `:atom`, `:atom_used`, `:binary`, `:code`,
  `:ets`. All in bytes.

  ## `vm: :system`

  `:process_count`, `:port_count`, `:atom_count`, `:run_queue`, `:reductions`.

  > #### `:reductions` has a side effect {: .warning}
  >
  > Reading it calls `:erlang.statistics(:reductions)`, which resets the VM's
  > "reductions since last call" counter for the whole node. If something else
  > in your system reads that value, declare this watch knowing it will see
  > zeros. Kepler's own budget accounting deliberately avoids it and uses
  > per-process reductions instead.

  ## `vm: :scheduler`

  `:utilization`, as a fraction between 0.0 and 1.0. Declaring it turns on the
  VM's `scheduler_wall_time` flag, which has a small but real steady-state
  cost — that is why it is opt-in rather than always reported. The first tick
  after startup reports no data, since a utilization needs two samples.
  """

  alias Kepler.Watch

  @typedoc "Carried between ticks so cumulative counters can be differenced."
  @type state :: %{scheduler: [tuple()] | nil}

  @doc "An empty sampling state."
  @spec initial_state() :: state()
  def initial_state, do: %{scheduler: nil}

  @doc """
  Samples every VM watch.

  Each group is read once and shared, so ten memory watches cost one
  `:erlang.memory/0`.
  """
  @spec sample([Watch.t()], state()) :: {%{atom() => number() | :no_data}, state()}
  def sample(watches, state) do
    groups = watches |> Enum.map(fn %Watch{source: {:vm, group}} -> group end) |> MapSet.new()

    readings = %{
      memory: if(MapSet.member?(groups, :memory), do: Map.new(:erlang.memory()), else: %{}),
      system: if(MapSet.member?(groups, :system), do: system(), else: %{})
    }

    {scheduler, state} =
      if MapSet.member?(groups, :scheduler), do: scheduler(state), else: {%{}, state}

    readings = Map.put(readings, :scheduler, scheduler)

    {Map.new(watches, &{&1.name, lookup(&1, readings)}), state}
  end

  defp lookup(%Watch{source: {:vm, group}, measure: %{key: key}}, readings) do
    readings |> Map.fetch!(group) |> Map.get(key, :no_data)
  end

  defp system do
    %{
      process_count: :erlang.system_info(:process_count),
      port_count: :erlang.system_info(:port_count),
      atom_count: :erlang.system_info(:atom_count),
      run_queue: :erlang.statistics(:run_queue),
      reductions: elem(:erlang.statistics(:reductions), 0)
    }
  end

  defp scheduler(state) do
    case :erlang.statistics(:scheduler_wall_time) do
      :undefined -> {%{utilization: :no_data}, state}
      current -> utilization(Enum.sort(current), state)
    end
  end

  defp utilization(current, %{scheduler: nil} = state) do
    {%{utilization: :no_data}, %{state | scheduler: current}}
  end

  defp utilization(current, %{scheduler: previous} = state) do
    {active, total} =
      current
      |> Enum.zip(previous)
      |> Enum.reduce({0, 0}, fn {{_id, a1, t1}, {_id2, a0, t0}}, {active, total} ->
        {active + a1 - a0, total + t1 - t0}
      end)

    value = if total > 0, do: active / total, else: :no_data

    {%{utilization: value}, %{state | scheduler: current}}
  end
end
