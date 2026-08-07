defmodule Kepler.Sink do
  @moduledoc """
  Where events go.

  Sinks are **named**, and a watch routes to them by name:

      config :kepler,
        sinks: [
          ops: {Kepler.Sink.Webhook, url: System.fetch_env!("KEPLER_OPS_URL")},
          siem: {Kepler.Sink.Webhook, url: System.fetch_env!("KEPLER_SIEM_URL"), secret: ...}
        ]

      watch :ratelimit_anomaly do
        source telemetry: [:my_app, :ratelimit, :reject]
        measure :rate
        fire when: value > 50, sustained: :timer.seconds(10)
        sink :siem, guarantee: :at_least_once
      end

  A watch that names no sink goes to all of them.

  Kepler ships two implementations. `Kepler.Sink.Webhook` is the one to use;
  `Kepler.Sink.Callback` hands the event to your own code, which is also how
  you get durable delivery today. Three adapters with no real users would mean
  getting this behaviour wrong in three directions at once with no signal about
  which one is right — so the third gets written the day it is pointed at
  something real.

  ## Egress classes

  Delivery semantics are not a formatting concern, so they are declared
  separately from the sink:

    * `:best_effort` — bounded buffer, drop on backpressure, count the drops.
      Correct for ops signals, and the only class implemented.
    * `:at_least_once` — durable local buffer, ack tracking, replay. Required
      for security signals, where a dropped event is a detection blind spot and
      an attacker who can generate volume can wash out their own trail.

  `guarantee: :at_least_once` is accepted, warns at boot, and behaves as
  best-effort. Declaring it now means your watches do not change when it lands.

  ## Writing one

  `c:init/1` runs once at boot; returning `{:error, reason}` fails the boot
  loudly rather than leaving you with a Kepler that delivers nowhere.

  `c:format/1` is optional and turns the event into whatever `c:deliver/2`
  needs — JSON for a webhook, CEF for a SIEM. Without it, `c:deliver/2`
  receives the `Kepler.Event` itself.

  `c:deliver/2` runs in a supervised task, off the poller, so it may block. It
  is not retried: returning `{:error, _}` counts a failed delivery and drops
  the event, which is the documented behaviour for a wedged endpoint.
  """

  alias Kepler.Event

  @typedoc "Whatever `c:init/1` returned; passed back to every `c:deliver/2`."
  @type state :: term()

  @typedoc "A sink as configured: a module, or a module with options."
  @type spec :: module() | {module(), keyword()}

  @typedoc "An initialised sink, ready to receive events."
  @type installed :: %{name: atom(), module: module(), state: state(), formats?: boolean()}

  @doc "Validates options and builds the sink's state. Runs once, at boot."
  @callback init(opts :: keyword()) :: {:ok, state()} | {:error, term()}

  @doc "Turns an event into what `c:deliver/2` takes. Optional; defaults to the event."
  @callback format(event :: Event.t()) :: term()

  @doc "Delivers one formatted event. Runs in a supervised task, off the poller."
  @callback deliver(payload :: term(), state :: state()) :: :ok | {:error, term()}

  @optional_callbacks format: 1

  @doc """
  Initialises every configured sink.

  Takes the `:sinks` keyword list — `[name: spec]` — and returns installed
  sinks in declaration order. Returns `{:error, message}` naming the sink that
  failed, so a typo in a webhook URL is a boot failure with a useful message
  rather than silence.
  """
  @spec build(keyword(spec())) :: {:ok, [installed()]} | {:error, String.t()}
  def build(sinks) do
    with :ok <- validate_shape(sinks) do
      sinks
      |> Enum.reduce_while({:ok, []}, &init_next/2)
      |> reverse()
    end
  end

  defp init_next({name, spec}, {:ok, acc}) do
    case init_one(name, spec) do
      {:ok, installed} -> {:cont, {:ok, [installed | acc]}}
      {:error, message} -> {:halt, {:error, message}}
    end
  end

  defp reverse({:ok, built}), do: {:ok, Enum.reverse(built)}
  defp reverse(error), do: error

  @doc "The installed sinks a watch routes to."
  @spec route([installed()], :all | [atom()]) :: [installed()]
  def route(sinks, :all), do: sinks
  def route(sinks, names), do: Enum.filter(sinks, &(&1.name in names))

  # A bare list of modules is the shape this used to take, and it is
  # indistinguishable from a keyword list because module names are atoms. Say
  # so rather than silently treating `Kepler.Sink.Webhook` as a sink name.
  defp validate_shape(sinks) when is_list(sinks) do
    case Enum.find(sinks, &module_shaped?/1) do
      nil ->
        :ok

      offender ->
        {:error,
         "sinks must be named, as `[ops: {Kepler.Sink.Webhook, url: ...}]`. Got " <>
           "#{inspect(offender)}, which names a module where a sink name belongs."}
    end
  end

  defp validate_shape(other) do
    {:error, "config :kepler, sinks: expected a keyword list, got #{inspect(other)}"}
  end

  defp module_shaped?({name, _spec}) when is_atom(name) do
    String.starts_with?(Atom.to_string(name), "Elixir.")
  end

  defp module_shaped?(_entry), do: true

  defp init_one(name, module) when is_atom(module), do: init_one(name, {module, []})

  defp init_one(name, {module, opts}) do
    case module.init(opts) do
      {:ok, state} ->
        {:ok,
         %{
           name: name,
           module: module,
           state: state,
           formats?: function_exported?(module, :format, 1)
         }}

      {:error, reason} ->
        {:error,
         "sink #{inspect(name)} (#{inspect(module)}) could not start: #{describe(reason)}"}

      other ->
        {:error, "sink #{inspect(name)}: #{inspect(module)}.init/1 returned #{inspect(other)}"}
    end
  end

  defp init_one(name, other) do
    {:error, "sink #{inspect(name)}: expected a module or {module, opts}, got #{inspect(other)}"}
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
