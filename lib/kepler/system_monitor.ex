defmodule Kepler.SystemMonitor do
  @moduledoc """
  Tier 0: thresholds the VM enforces on Kepler's behalf.

  `:erlang.system_monitor/2` costs nothing in steady state. You hand the VM a
  set of thresholds and a message arrives only when one is exceeded — no
  polling, no sampling, no handler on a hot path. It is the cheapest signal
  available on the BEAM and the first place to look when you want to know about
  long garbage collections, oversized heaps, or ports that keep going busy.

      watch :long_gc do
        source system_monitor: {:long_gc, 500}
        fire immediately
      end

  ## There is only one

  A node has exactly one system monitor, and setting it replaces whatever was
  there. `:observer` uses it. `:recon` uses it. Your own code may use it.
  Kepler therefore checks first and, by default, **yields**: if something else
  holds the monitor, Kepler logs which watches are inactive and leaves the
  existing monitor alone.

  Set `config :kepler, system_monitor: [takeover: true]` if you would rather
  Kepler win — but understand that this breaks whoever held it, silently, from
  their point of view.

  On shutdown Kepler restores the previous monitor if it still owns it.

  ## Thresholds

  Several watches may declare the same monitor type with different thresholds.
  Kepler installs the most sensitive of them and routes each message to the
  watches whose own threshold it actually exceeded, so a `{:long_gc, 500}` and
  a `{:long_gc, 2_000}` watch behave independently rather than the second one
  firing on every message the first one wanted.
  """

  use GenServer

  require Logger

  alias Kepler.Poller
  alias Kepler.Registry
  alias Kepler.Watch

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    case Enum.filter(Registry.specs().watches, &match?({:system_monitor, _spec}, &1.source)) do
      [] -> :ignore
      watches -> claim(watches, Keyword.get(opts, :takeover, false))
    end
  end

  @impl GenServer
  def handle_info({:monitor, pid, type, info}, state) do
    Enum.each(state.routes[type] || [], &route(&1, pid, type, info))
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    restore(state.previous)
    :ok
  end

  @doc """
  The value a monitor message reports, for the type that has a threshold.

  Exposed for testing; there is no reason to call it.
  """
  @spec observed(atom(), term()) :: number() | nil
  def observed(type, info) when type in [:long_gc, :long_schedule], do: lookup(info, :timeout)
  def observed(:large_heap, info), do: lookup(info, :heap_size)
  def observed(_type, _info), do: nil

  defp claim(watches, takeover) do
    case {:erlang.system_monitor(), takeover} do
      {:undefined, _takeover} -> install(watches, :undefined)
      {previous, true} -> install(watches, previous)
      {previous, false} -> yield(watches, previous)
    end
  end

  defp install(watches, previous) do
    :erlang.system_monitor(self(), options(watches))

    {:ok, %{routes: routes(watches), previous: previous}}
  end

  defp yield(watches, {pid, _options}) do
    Logger.warning(
      "[kepler] #{inspect(pid)} already holds this node's system monitor, so these watches " <>
        "are inactive: #{Enum.map_join(watches, ", ", &inspect(&1.name))}. A node has only " <>
        "one system monitor. Set `config :kepler, system_monitor: [takeover: true]` to claim " <>
        "it anyway."
    )

    :ignore
  end

  # The VM takes one threshold per type, so the most sensitive watch wins and
  # routing sorts out who actually cares about each message.
  defp options(watches) do
    watches
    |> Enum.map(& &1.source)
    |> Enum.reduce(%{}, fn {:system_monitor, spec}, acc -> merge_option(acc, spec) end)
    |> Enum.map(fn
      {type, nil} -> type
      {type, threshold} -> {type, threshold}
    end)
  end

  defp merge_option(acc, {type, threshold}) do
    Map.update(acc, type, threshold, &min(&1, threshold))
  end

  defp merge_option(acc, type), do: Map.put_new(acc, type, nil)

  defp routes(watches) do
    Enum.group_by(watches, fn %Watch{source: {:system_monitor, spec}} -> type_of(spec) end)
  end

  defp type_of({type, _threshold}), do: type
  defp type_of(type), do: type

  defp route(watch, pid, type, info) do
    if exceeded?(watch, type, info) do
      Poller.occurred(watch.name, %{detail: detail(pid, info)})
    end
  end

  defp exceeded?(%Watch{source: {:system_monitor, {type, threshold}}}, type, info) do
    case observed(type, info) do
      nil -> true
      value -> value >= threshold
    end
  end

  defp exceeded?(_watch, _type, _info), do: true

  defp detail(pid, info) when is_list(info), do: [{:pid, inspect(pid)} | info]
  defp detail(pid, info), do: [pid: inspect(pid), info: info]

  defp lookup(info, key) when is_list(info), do: Keyword.get(info, key)
  defp lookup(_info, _key), do: nil

  defp restore(:undefined), do: :erlang.system_monitor(:undefined)
  defp restore({pid, options}), do: :erlang.system_monitor(pid, options)
end
