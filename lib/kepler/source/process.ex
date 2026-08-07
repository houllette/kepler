defmodule Kepler.Source.Process do
  @moduledoc """
  Tier 2: named processes, read on the tick.

  Never `:erlang.processes()`. On a node with half a million processes that is
  ruinous at 1 Hz, and it is the single easiest way to turn a lightweight
  observer into the thing you are debugging. Kepler reads a declared watchlist
  and nothing else.

  Watches on the same process are read together — one `Process.info/2` call per
  target per tick, regardless of how many measurements you declared on it.

  ## Measurements

  `:message_queue_len`, `:memory`, `:heap_size`, `:total_heap_size`,
  `:stack_size`, `:reductions`, and `:alive`.

  `:alive` is `1` or `0`, so "the exporter died" is a condition you can write:

      watch :exporter_down do
        source process: MyApp.Exporter
        measure :alive
        fire when: value == 0, sustained: :timer.seconds(10)
      end

  Every other measurement reports no data when the process is not running, so a
  watch on a restarting process holds its state rather than firing on the gap.
  """

  alias Kepler.Watch

  @doc """
  Samples every process watch, grouped by target.

  Returns a map of watch name to value, using `:no_data` for a target that is
  not currently running.
  """
  @spec sample([Watch.t()]) :: %{atom() => number() | :no_data}
  def sample(watches) do
    watches
    |> Enum.group_by(fn %Watch{source: {:process, target}} -> target end)
    |> Enum.flat_map(&sample_target/1)
    |> Map.new()
  end

  defp sample_target({target, watches}) do
    pid = resolve(target)
    info = info(pid, keys(watches))

    Enum.map(watches, fn watch -> {watch.name, read(watch.measure.key, pid, info)} end)
  end

  defp keys(watches) do
    watches
    |> Enum.map(& &1.measure.key)
    |> Enum.reject(&(&1 == :alive))
    |> Enum.uniq()
  end

  defp resolve(target) when is_pid(target) do
    if Process.alive?(target), do: target, else: nil
  end

  defp resolve(target) when is_atom(target), do: Process.whereis(target)

  defp info(nil, _keys), do: nil
  defp info(_pid, []), do: []
  defp info(pid, keys), do: Process.info(pid, keys)

  defp read(:alive, nil, _info), do: 0
  defp read(:alive, _pid, _info), do: 1
  defp read(_key, nil, _info), do: :no_data
  defp read(_key, _pid, nil), do: :no_data

  defp read(key, _pid, info) do
    case Keyword.fetch(info, key) do
      {:ok, value} when is_number(value) -> value
      _other -> :no_data
    end
  end
end
