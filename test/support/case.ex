defmodule Kepler.Case do
  @moduledoc false
  # Starts a Kepler tree per test with explicit config. The `:kepler`
  # application itself is stopped in test_helper.exs, so the named processes
  # are free and each test gets a clean install.

  use ExUnit.CaseTemplate

  using do
    quote do
      import Kepler.Case
    end
  end

  @doc "Starts a supervised Kepler with `opts`, ticking only when told to."
  def start_kepler!(opts) do
    opts
    |> Keyword.put_new(:tick, 60_000)
    |> Keyword.put_new(:sinks, [collect_to(self())])
    |> then(&ExUnit.Callbacks.start_supervised!({Kepler.Supervisor, &1}))
  end

  @doc "A named sink that forwards every event to `pid` as `{:kepler_event, event}`."
  def collect_to(pid, name \\ :test) do
    {name, {Kepler.Sink.Callback, handler: &send(pid, {:kepler_event, &1})}}
  end

  @doc "Registers a process that accumulates messages without consuming them."
  def start_stuck_process!(name) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    Process.register(pid, name)

    # `Process.exit/2` is asynchronous, and the registered name is only freed
    # once the process is actually gone — so wait, or the next test races it.
    ExUnit.Callbacks.on_exit(fn -> await_exit(pid) end)

    pid
  end

  defp await_exit(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end
end
