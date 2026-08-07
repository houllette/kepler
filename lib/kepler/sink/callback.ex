defmodule Kepler.Sink.Callback do
  @moduledoc """
  Calls a function in your application with each event.

  Use this when the event should go somewhere Kepler has no business knowing
  about — your own Oban worker, a PubSub broadcast, a test process.

      config :kepler,
        sinks: [alerts: {Kepler.Sink.Callback, handler: {MyApp.Alerts, :handle_kepler_event}}]

  `:handler` is either a one-arity function or a `{module, function}` pair. The
  module and function must exist at boot, so a typo is a boot failure rather
  than a silent non-delivery.

  In tests, a closure over the test pid is usually what you want:

      [test: {Kepler.Sink.Callback, handler: &send(test_pid, {:kepler, &1})}]

  The handler runs in a supervised task, not on the poller, so it may block —
  but it is called once per event with no retry, and raising counts as a failed
  delivery.

  Handing the event to a queue you already run is the supported way to get
  at-least-once delivery. Kepler deliberately has no durable buffer of its own,
  so this is the seam where you add one.
  """

  @behaviour Kepler.Sink

  alias Kepler.Event

  @impl Kepler.Sink
  def init(opts), do: resolve(Keyword.get(opts, :handler))

  @impl Kepler.Sink
  def deliver(%Event{} = event, handler) do
    handler.(event)
    :ok
  rescue
    exception -> {:error, Exception.message(exception)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # A sink runs host code, which is a genuine boundary: a raising handler
  # should be a counted delivery failure, not something that takes the delivery
  # task down and buries the reason in a supervisor report.

  defp resolve(handler) when is_function(handler, 1), do: {:ok, handler}

  defp resolve({module, function}) when is_atom(module) and is_atom(function) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, 1) do
      {:ok, Function.capture(module, function, 1)}
    else
      {:error, "#{inspect(module)}.#{function}/1 is not defined"}
    end
  end

  defp resolve(nil), do: {:error, "a :handler is required"}

  defp resolve(other) do
    {:error,
     "invalid :handler #{inspect(other)}; expected a 1-arity function or {module, function}"}
  end
end
