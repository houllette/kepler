defmodule Kepler.Event do
  @moduledoc """
  The event a watch fires. Kepler's entire output.

  ## The contract

  The struct is split in two, and the split is the most important decision in
  the schema.

  **The core is small and fully required.** `id`, `node`, `watch`, `timestamp`,
  `severity`, and `state` are always present and always populated. A consumer
  can route on any of them without a nil check, forever.

  **`context` is explicitly best-effort.** Everything consumer-specific lives
  there, and **keys that do not apply are absent rather than null** — a
  telemetry watch has no `"stacktrace"`, a crash watch has no `"measurement"`.

  The failure mode this avoids: if the core had to satisfy a SIEM, an
  autoscaler, and someone debugging an incident simultaneously, it would
  degrade into a union of optional fields where nothing is guaranteed and
  every consumer writes nil checks forever.

  ## Payload

  ```json
  {
    "schema": "kepler.event/1",
    "id": "01920f3c-6a1b-7c4e-9f00-3d2c1b0a9e8f",
    "node": "app@10.0.0.1",
    "watch": "checkout_latency",
    "timestamp": "2026-08-06T12:34:56.789Z",
    "severity": "critical",
    "state": "firing",
    "context": {
      "source": {"type": "telemetry", "event": "my_app.checkout.stop"},
      "tier": 1,
      "condition": "value > 2000",
      "debounce": {"sustained_ms": 30000, "cooldown_ms": 0},
      "measurement": {
        "key": "duration", "aggregate": "p99", "unit": "millisecond",
        "value": 2431, "previous": 1980, "delta": 451, "rate": 451.0,
        "window_ms": 1000
      },
      "meta": {"team": "payments"},
      "kepler": {"version": "0.1.0", "share": 0.0008}
    }
  }
  ```

  `watch` is the stable event id — route on it. Renaming a watch is a breaking
  change for whoever receives it. `state` is `"firing"` or `"resolved"`.

  ## Terms JSON cannot hold

  `context` carries whatever your application put there, which will not always
  be JSON-shaped — a crash reason is a tuple, a `process_state` is whatever
  your `GenServer` was holding. Rather than fail to encode, which would drop
  the event, Kepler renders them: atoms and tuples become strings and lists,
  pids and refs become their `inspect/1` form, keyword lists become objects,
  and nesting deeper than #{8} levels becomes `"..."`.
  """

  alias Kepler.Watch

  @schema "kepler.event/1"
  @max_depth 8

  @enforce_keys [:id, :node, :watch, :timestamp, :severity, :state]
  defstruct [:id, :node, :watch, :timestamp, :severity, :state, context: %{}]

  @typedoc "Whether the condition became true or stopped being true."
  @type state :: :firing | :resolved

  @type t :: %__MODULE__{
          id: String.t(),
          node: node(),
          watch: atom(),
          timestamp: DateTime.t(),
          severity: Watch.severity(),
          state: state(),
          context: map()
        }

  @doc """
  Builds an event for `watch` entering `state`.

  `reading` is whatever the source produced. A sampled watch passes `:value`,
  `:prev`, `:delta`, `:rate`, and `:window_ms`; a discrete one passes
  `:detail`. Both may pass `:recent`, `:enriched`, and `:overhead`. Anything
  absent is simply left out of the context.
  """
  @spec new(Watch.t(), state(), map()) :: t()
  def new(%Watch{} = watch, state, reading) do
    %__MODULE__{
      id: generate_id(),
      node: node(),
      watch: watch.name,
      timestamp: DateTime.utc_now(:millisecond),
      severity: watch.severity,
      state: state,
      context: context(watch, reading)
    }
  end

  @doc "The wire payload, with string keys and JSON-safe values."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = event) do
    %{
      "schema" => @schema,
      "id" => event.id,
      "node" => Atom.to_string(event.node),
      "watch" => Atom.to_string(event.watch),
      "timestamp" => DateTime.to_iso8601(event.timestamp),
      "severity" => Atom.to_string(event.severity),
      "state" => Atom.to_string(event.state),
      "context" => sanitize(event.context, 0)
    }
  end

  @doc "The wire payload as JSON iodata, ready to hand to a transport."
  @spec to_json(t()) :: iodata()
  def to_json(%__MODULE__{} = event), do: event |> to_map() |> JSON.encode_to_iodata!()

  @doc "Kepler's version, as reported in every payload."
  @spec version() :: String.t()
  def version do
    case :application.get_key(:kepler, :vsn) do
      {:ok, vsn} -> List.to_string(vsn)
      :undefined -> "0.0.0"
    end
  end

  # Absent rather than null: a key in `context` means the value is real.
  defp context(watch, reading) do
    %{
      source: source(watch.source),
      tier: watch.tier,
      debounce: %{sustained_ms: watch.sustained, cooldown_ms: watch.cooldown}
    }
    |> put_present(:condition, watch.condition_source)
    |> put_present(:measurement, measurement(watch, reading))
    |> put_present(:detail, Map.get(reading, :detail))
    |> put_present(:enriched, Map.get(reading, :enriched))
    |> put_present(:recent, Map.get(reading, :recent))
    |> put_present(:meta, presence(watch.meta))
    |> Map.put(:kepler, kepler(reading))
  end

  defp put_present(context, _key, nil), do: context
  defp put_present(context, key, value), do: Map.put(context, key, value)

  defp presence(empty) when empty == %{}, do: nil
  defp presence([]), do: nil
  defp presence(value), do: value

  defp measurement(%Watch{measure: nil}, _reading), do: nil

  defp measurement(%Watch{measure: measure} = watch, reading) do
    case Map.fetch(reading, :value) do
      :error ->
        nil

      {:ok, value} ->
        %{
          key: measure.key,
          aggregate: Watch.aggregate_name(measure.aggregate),
          unit: watch.unit && elem(watch.unit, 1),
          value: value,
          previous: Map.get(reading, :prev),
          delta: Map.get(reading, :delta),
          rate: Map.get(reading, :rate),
          window_ms: Map.get(reading, :window_ms)
        }
    end
  end

  defp source({:telemetry, event}) do
    %{type: :telemetry, event: Enum.map_join(event, ".", &Atom.to_string/1)}
  end

  defp source({:process, target}), do: %{type: :process, target: inspect(target)}
  defp source({:vm, group}), do: %{type: :vm, group: group}

  defp source({:system_monitor, {type, threshold}}) do
    %{type: :system_monitor, monitor: type, threshold: threshold}
  end

  defp source({:system_monitor, type}), do: %{type: :system_monitor, monitor: type}
  defp source({:supervisor_report, kind}), do: %{type: :supervisor_report, report: kind}
  defp source({:crash_report, kind}), do: %{type: :crash_report, report: kind}

  defp kepler(reading) do
    reading
    |> Map.get(:overhead, %{})
    |> Map.put(:version, version())
  end

  # -- rendering arbitrary host terms ------------------------------------

  defp sanitize(_term, depth) when depth > @max_depth, do: "..."

  defp sanitize(term, _depth) when is_number(term) or is_boolean(term) or is_nil(term), do: term

  defp sanitize(term, _depth) when is_binary(term) do
    if String.valid?(term), do: term, else: inspect(term)
  end

  defp sanitize(term, _depth) when is_atom(term), do: Atom.to_string(term)

  defp sanitize(%DateTime{} = term, _depth), do: DateTime.to_iso8601(term)
  defp sanitize(%NaiveDateTime{} = term, _depth), do: NaiveDateTime.to_iso8601(term)
  defp sanitize(%Date{} = term, _depth), do: Date.to_iso8601(term)
  defp sanitize(%Time{} = term, _depth), do: Time.to_iso8601(term)

  defp sanitize(%_struct{} = term, depth), do: term |> Map.from_struct() |> sanitize(depth)

  defp sanitize(term, depth) when is_map(term) do
    Map.new(term, fn {key, value} -> {sanitize_key(key), sanitize(value, depth + 1)} end)
  end

  defp sanitize([], _depth), do: []

  defp sanitize(term, depth) when is_list(term) do
    if Keyword.keyword?(term) do
      sanitize(Map.new(term), depth)
    else
      Enum.map(term, &sanitize(&1, depth + 1))
    end
  end

  defp sanitize(term, depth) when is_tuple(term), do: sanitize(Tuple.to_list(term), depth)

  defp sanitize(term, _depth), do: inspect(term)

  defp sanitize_key(key) when is_binary(key), do: key
  defp sanitize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp sanitize_key(key), do: inspect(key)

  # UUIDv7: a millisecond timestamp followed by randomness, so ids sort in the
  # order the events happened without needing a coordinator.
  defp generate_id do
    <<rand_a::12, rand_b::62, _rest::bitstring>> = :crypto.strong_rand_bytes(10)
    milliseconds = System.system_time(:millisecond)

    encode_uuid(<<milliseconds::big-48, 7::4, rand_a::12, 2::2, rand_b::62>>)
  end

  defp encode_uuid(<<a::binary-4, b::binary-2, c::binary-2, d::binary-2, e::binary-6>>) do
    Enum.map_join([a, b, c, d, e], "-", &Base.encode16(&1, case: :lower))
  end
end
