defmodule Kepler.Registry do
  @moduledoc """
  Owns everything installed at boot: counters, ring buffers, the `:telemetry`
  attachments, and the `:logger` handler behind report sources.

  It is deliberately inert. All of its work happens in `init/1`, and after that
  it holds references and answers one question. A process that does nothing is
  a process that does not crash, which matters because the ETS tables behind
  ring buffers die with their owner — putting them here rather than in the
  poller means a poller restart does not orphan a live telemetry handler
  writing to a dead table.

  Kepler's supervisor uses `:rest_for_one`, so if this process ever does go
  down, the poller and system monitor are restarted behind it and everything is
  reinstalled together.
  """

  use GenServer

  require Logger

  alias Kepler.RingBuffer
  alias Kepler.Source
  alias Kepler.Watch

  @typedoc "Everything the poller needs to run a tick."
  @type specs :: %{
          watches: [Watch.t()],
          counters: %{atom() => :counters.counters_ref()},
          rings: %{atom() => RingBuffer.t()},
          enrichers: %{atom() => RingBuffer.t()},
          conditions: %{atom() => (Kepler.Context.t() -> boolean())}
        }

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Everything installed, for the poller and the system monitor."
  @spec specs() :: specs()
  def specs, do: GenServer.call(__MODULE__, :specs)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    watches =
      if Keyword.fetch!(opts, :enabled), do: collect(Keyword.fetch!(opts, :watches)), else: []

    warn_about_guarantees(watches)

    rings = Map.new(Enum.filter(watches, & &1.recent), &{&1.name, RingBuffer.new(&1.recent.size)})
    enrichers = build_enrichers(watches)
    conditions = Map.new(Enum.filter(watches, & &1.condition), &{&1.name, capture(&1.condition)})
    {counters, entries} = install_telemetry(watches, rings, enrichers)

    {:ok,
     %{
       watches: watches,
       counters: counters,
       rings: rings,
       enrichers: enrichers,
       conditions: conditions,
       handlers: attach(entries),
       reports: install_reports(watches, rings),
       scheduler_flag: enable_scheduler_wall_time(watches)
     }}
  end

  @impl GenServer
  def handle_call(:specs, _from, state) do
    {:reply, Map.take(state, [:watches, :counters, :rings, :enrichers, :conditions]), state}
  end

  @impl GenServer
  def terminate(_reason, state) do
    Enum.each(state.handlers, &:telemetry.detach/1)
    Enum.each(Map.values(state.rings), &RingBuffer.destroy/1)
    Enum.each(Map.values(state.enrichers), &RingBuffer.destroy/1)
    if state.reports != :ignore, do: Source.Report.uninstall()
    if state.scheduler_flag, do: :erlang.system_flag(:scheduler_wall_time, false)
    :ok
  end

  # -- installation ------------------------------------------------------

  defp collect(modules) do
    watches = Enum.flat_map(modules, & &1.__kepler_watches__())

    case duplicates(watches) do
      [] ->
        watches

      names ->
        raise ArgumentError,
              "Kepler watch names must be unique across every configured module, but " <>
                "#{Enum.map_join(names, ", ", &inspect/1)} appears more than once. " <>
                "Watch names are the event ids consumers route on."
    end
  end

  defp duplicates(watches) do
    watches
    |> Enum.frequencies_by(& &1.name)
    |> Enum.filter(fn {_name, count} -> count > 1 end)
    |> Enum.map(fn {name, _count} -> name end)
  end

  # Telemetry enrichment needs somewhere to put the fields it takes off each
  # event. One slot is enough: what matters at fire time is the latest.
  defp build_enrichers(watches) do
    watches
    |> Enum.filter(&(&1.enrich != [] and match?({:telemetry, _event}, &1.source)))
    |> Map.new(&{&1.name, RingBuffer.new(1)})
  end

  defp install_telemetry(watches, rings, enrichers) do
    watches
    |> Enum.filter(&match?({:telemetry, _event}, &1.source))
    |> Enum.reduce({%{}, %{}}, fn watch, {counters, entries} ->
      {ref, entry} =
        Source.Telemetry.install(
          watch,
          capture(watch.filter),
          rings[watch.name],
          enrichers[watch.name]
        )

      event = elem(watch.source, 1)

      {Map.put(counters, watch.name, ref), Map.update(entries, event, [entry], &[entry | &1])}
    end)
  end

  defp attach(entries) do
    Enum.map(entries, fn {event, event_entries} ->
      id = {__MODULE__, event}

      # A previous incarnation may still be attached if it was killed rather
      # than shut down, and :telemetry refuses a duplicate id.
      :telemetry.detach(id)
      :ok = :telemetry.attach(id, event, &Source.Telemetry.handle/4, Enum.reverse(event_entries))

      id
    end)
  end

  defp install_reports(watches, rings) do
    watches
    |> Enum.filter(
      &match?({kind, _spec} when kind in [:crash_report, :supervisor_report], &1.source)
    )
    |> Enum.reduce(%{}, &add_routes(&1, rings, &2))
    |> Source.Report.install()
  end

  defp add_routes(watch, rings, routes) do
    route = %{name: watch.name, enrich: watch.enrich, ring: rings[watch.name]}

    watch.source
    |> Source.Report.labels_for_source()
    |> Enum.reduce(routes, &Map.update(&2, &1, [route], fn existing -> existing ++ [route] end))
  end

  # Declared now, implemented later. Saying so at boot is the difference
  # between a deferred feature and a silent lie about delivery.
  defp warn_about_guarantees(watches) do
    asked =
      for watch <- watches,
          {sink, :at_least_once} <- watch.guarantees,
          do: "#{watch.name} -> #{inspect(sink)}"

    if asked != [] do
      Logger.warning(
        "[kepler] these watches ask for guarantee: :at_least_once, which is not implemented " <>
          "yet and will be delivered best-effort: #{Enum.join(asked, ", ")}. Route them " <>
          "through Kepler.Sink.Callback into a durable queue if you cannot afford drops."
      )
    end
  end

  # Scheduler utilization needs a VM flag that costs something to leave on, so
  # it is enabled only if a watch asked for it — and only turned off again on
  # the way out if Kepler is the one who turned it on.
  defp enable_scheduler_wall_time(watches) do
    if Enum.any?(watches, &match?({:vm, :scheduler}, &1.source)) do
      :erlang.system_flag(:scheduler_wall_time, true) == false
    else
      false
    end
  end

  defp capture(nil), do: nil
  defp capture({module, function}), do: Function.capture(module, function, arity(function))

  defp arity(function) do
    if String.starts_with?(Atom.to_string(function), "__kepler_filter_"), do: 2, else: 1
  end
end
