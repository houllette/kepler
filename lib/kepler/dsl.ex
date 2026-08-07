defmodule Kepler.DSL do
  @moduledoc """
  The macros behind `use Kepler`.

  You do not call anything here directly — `use Kepler` imports `watch/2`, and
  `watch/2` imports the rest for the duration of its block. See `Kepler` for
  the language itself.

  Functions prefixed with `__` are called by the generated code and are not
  part of the public interface.
  """

  alias Kepler.CompileError
  alias Kepler.DSL.Compiler

  @doc """
  Declares a watch.

  The block accepts `source/1`, `measure/1`, `measure/2`, `measure/3`,
  `fire/1`, `fire/2`, `filter/1`, `enrich/1`, `recent/1`, `severity/1`,
  `sink/1`, `sink/2`, and `meta/1`. Those names are imported for the
  duration of the block and withdrawn afterwards, so `use Kepler` leaves only
  `watch/2` in scope and generic names like `filter` and `context` cannot
  collide with the rest of your module.
  """
  defmacro watch(name, do: block) do
    quote do
      Kepler.DSL.__open__(__MODULE__, unquote(name), __ENV__)

      import Kepler.DSL,
        only: [
          source: 1,
          measure: 1,
          measure: 2,
          measure: 3,
          fire: 1,
          fire: 2,
          filter: 1,
          enrich: 1,
          recent: 1,
          severity: 1,
          sink: 1,
          sink: 2,
          meta: 1
        ]

      unquote(block)

      # Re-importing supersedes the selection above, which is what withdraws
      # the block-only names again.
      import Kepler.DSL, only: [watch: 2]

      Kepler.DSL.__close__(__MODULE__)
    end
  end

  @doc """
  Sets where the watch's number comes from. Exactly one per watch.

      source telemetry: [:my_app, :checkout, :stop]
      source process: MyApp.ExportWorker
      source vm: :memory
      source system_monitor: {:long_gc, 500}
  """
  defmacro source(spec) do
    quote(do: Kepler.DSL.__source__(__MODULE__, unquote(spec)))
  end

  @doc """
  Sets what to measure. See `measure/2` for aggregates other than a gauge.

      measure :message_queue_len
      measure :count
  """
  defmacro measure(key) do
    quote(do: Kepler.DSL.__measure__(__MODULE__, unquote(key), []))
  end

  @doc """
  Sets what to measure, with an aggregate.

      measure :duration, :average
      measure :duration, percentile: 99, unit: {:native, :millisecond}
  """
  defmacro measure(key, opts) do
    quote(do: Kepler.DSL.__measure__(__MODULE__, unquote(key), unquote(opts)))
  end

  @doc """
  Sets what to measure, with a named aggregate and options.

      measure :duration, :average, unit: {:native, :millisecond}
  """
  defmacro measure(key, aggregate, opts) do
    quote do
      Kepler.DSL.__measure__(
        __MODULE__,
        unquote(key),
        {unquote(aggregate), unquote(opts)}
      )
    end
  end

  @doc """
  Sets the condition and its debounce, or `immediately` for a system monitor.

      fire when: value > 2_000, sustained: :timer.seconds(30)
      fire when: backlog and p99_rising, cooldown: :timer.minutes(5), resolve: true
      fire immediately

  The `when:` expression is captured unevaluated and compiled into a function
  on your module. Everything else is evaluated normally at compile time.
  """
  defmacro fire(spec)

  defmacro fire({:immediately, _meta, ctx}) when is_atom(ctx) do
    quote(do: Kepler.DSL.__fire__(__MODULE__, nil, nil, [], true))
  end

  defmacro fire(opts) when is_list(opts) do
    build_fire(opts, false)
  end

  @doc """
  `fire immediately` with debounce options.

      fire immediately, cooldown: :timer.minutes(1)
  """
  defmacro fire(immediately, opts)

  defmacro fire({:immediately, _meta, ctx}, opts) when is_atom(ctx) do
    quote(do: Kepler.DSL.__fire__(__MODULE__, nil, nil, unquote(opts), true))
  end

  @doc """
  Discards events that do not match, before they are counted.

  Available names are `measurements` and `metadata` (also spelled `meta`).
  Costs one function call per event on the emitting process, so keep it to a
  comparison.

      filter metadata.status == :error
  """
  defmacro filter(expr) do
    quote(do: Kepler.DSL.__filter__(__MODULE__, unquote(Macro.escape(expr))))
  end

  @doc """
  Keeps the last N observations to attach to the event when the watch fires.

      recent 25
      recent size: 25, keys: [:user_id, :path]

  An event that says "the queue passed 10,000" is a number going up. One that
  also carries the last 25 things through the queue is actionable.

  On a telemetry source this costs one ETS write per event, so `keys:` is worth
  setting — metadata can be large, and a webhook payload should not be.
  """
  defmacro recent(spec) do
    quote(do: Kepler.DSL.__recent__(__MODULE__, unquote(spec)))
  end

  @doc """
  Names the fields to pull into the event's context when the watch fires.

      enrich [:stacktrace, :process_state, :request_context]   # a report source
      enrich [:remote_ip, :user_id, :path]                     # a telemetry source

  On a report source these are read out of the report OTP already assembled, so
  they are free. On a telemetry source they are metadata keys, captured as
  events arrive — one ETS write per event, the same cost as `recent/1`.

  See `Kepler.Source.Report` for the report vocabulary.
  """
  defmacro enrich(fields) do
    quote(do: Kepler.DSL.__enrich__(__MODULE__, unquote(fields)))
  end

  @doc """
  How loudly a consumer should react. Defaults to `:warning`.

      severity :critical

  One of `:info`, `:warning`, `:error`, or `:critical`. Unlike everything else
  about a watch this is always present on the event, so a consumer can route on
  it without a nil check.
  """
  defmacro severity(level) do
    quote(do: Kepler.DSL.__severity__(__MODULE__, unquote(level)))
  end

  @doc """
  Routes this watch to a named sink. Repeat for several.

      sink :siem
      sink :ops

  A watch with no `sink` declaration goes to every configured sink. Naming one
  narrows it to the sinks you name. See `sink/2` for delivery guarantees.
  """
  defmacro sink(name) do
    quote(do: Kepler.DSL.__sink__(__MODULE__, unquote(name), []))
  end

  @doc """
  Routes this watch to a named sink, asking for a delivery guarantee.

      sink :siem, guarantee: :at_least_once

  `:best_effort` is the default and the only guarantee implemented: a bounded
  buffer, drops on backpressure, and a count of what was dropped.

  `:at_least_once` is accepted, warns at boot, and **behaves as best-effort**.
  It is declared now because a dropped security event is a detection blind
  spot — an attacker who can generate volume can wash out their own trail — and
  that is a different system, not a formatting option. Declaring it means your
  watches do not have to change when it lands.
  """
  defmacro sink(name, opts) do
    quote(do: Kepler.DSL.__sink__(__MODULE__, unquote(name), unquote(opts)))
  end

  @doc """
  Static key/value pairs copied verbatim into every event this watch emits.

  This is how a generic consumer routes without Kepler knowing anything about
  it.

      meta severity: :page, runbook: "https://runbooks.example/checkout"
  """
  defmacro meta(pairs) do
    quote(do: Kepler.DSL.__meta__(__MODULE__, unquote(pairs)))
  end

  defp build_fire(opts, immediate) do
    {condition, rest} = Keyword.pop(opts, :when)
    source = condition && Macro.to_string(condition)

    quote do
      Kepler.DSL.__fire__(
        __MODULE__,
        unquote(Macro.escape(condition)),
        unquote(source),
        unquote(rest),
        unquote(immediate)
      )
    end
  end

  # -- called by generated code ------------------------------------------

  @doc false
  def __open__(module, name, env) when is_atom(name) do
    if Module.get_attribute(module, :kepler_current) do
      raise CompileError, message: "watch #{inspect(name)} cannot be nested inside another watch"
    end

    Module.put_attribute(module, :kepler_current, %{
      name: name,
      file: env.file,
      line: env.line,
      source: nil,
      measure: nil,
      condition_ast: nil,
      condition_source: nil,
      filter_ast: nil,
      immediate: false,
      sustained: 0,
      cooldown: 0,
      notify_resolved: false,
      recent: nil,
      enrich: [],
      severity: :warning,
      sinks: :all,
      guarantees: %{},
      meta: %{}
    })
  end

  def __open__(_module, name, _env) do
    raise CompileError, message: "watch names must be atoms, got: #{inspect(name)}"
  end

  @doc false
  def __close__(module) do
    current = Module.get_attribute(module, :kepler_current)
    Module.put_attribute(module, :kepler_current, nil)
    Module.put_attribute(module, :kepler_watches, current)
  end

  @doc false
  def __source__(module, spec) do
    update(module, fn current ->
      if current.source do
        Compiler.bail!(
          current,
          "declares more than one source; a watch observes exactly one source"
        )
      end

      %{current | source: Compiler.source!(spec, current)}
    end)
  end

  @doc false
  def __measure__(module, key, opts) do
    update(module, &%{&1 | measure: {key, opts}})
  end

  @doc false
  def __fire__(module, condition_ast, condition_source, opts, immediate) do
    update(module, fn current ->
      %{
        current
        | condition_ast: condition_ast,
          condition_source: condition_source,
          immediate: immediate,
          sustained: duration!(opts, :sustained, current),
          cooldown: duration!(opts, :cooldown, current),
          notify_resolved: boolean!(opts, :resolve, current)
      }
    end)
  end

  @doc false
  def __filter__(module, expr) do
    update(module, &%{&1 | filter_ast: expr})
  end

  @doc false
  def __recent__(module, size) when is_integer(size) and size > 0 do
    update(module, &%{&1 | recent: %{size: size, keys: :all}})
  end

  def __recent__(module, opts) when is_list(opts) do
    update(module, fn current ->
      size = Keyword.get(opts, :size, 25)
      keys = Keyword.get(opts, :keys, :all)

      unless is_integer(size) and size > 0 do
        Compiler.bail!(current, "recent size must be a positive integer, got: #{inspect(size)}")
      end

      %{current | recent: %{size: size, keys: keys}}
    end)
  end

  def __recent__(module, other) do
    module
    |> Module.get_attribute(:kepler_current)
    |> Compiler.bail!(
      "has an invalid `recent` #{inspect(other)}; expected a positive integer, " <>
        "or size:/keys: options"
    )
  end

  @doc false
  def __enrich__(module, fields) do
    update(module, fn current ->
      unless is_list(fields) and Enum.all?(fields, &is_atom/1) do
        Compiler.bail!(
          current,
          "has an invalid `enrich` #{inspect(fields)}; expected a list of atoms"
        )
      end

      %{current | enrich: Enum.uniq(current.enrich ++ fields)}
    end)
  end

  @doc false
  def __severity__(module, level) do
    update(module, fn current ->
      unless level in Kepler.Watch.severities() do
        known = Enum.map_join(Kepler.Watch.severities(), ", ", &inspect/1)
        Compiler.bail!(current, "has an unknown severity #{inspect(level)}; expected #{known}")
      end

      %{current | severity: level}
    end)
  end

  @doc false
  def __sink__(module, name, opts) do
    update(module, fn current ->
      unless is_atom(name) and not is_nil(name) do
        Compiler.bail!(current, "has an invalid sink name #{inspect(name)}; expected an atom")
      end

      guarantee = guarantee!(opts, current)
      declared = if current.sinks == :all, do: [], else: current.sinks

      %{
        current
        | sinks: declared ++ [name],
          guarantees: Map.put(current.guarantees, name, guarantee)
      }
    end)
  end

  @doc false
  def __meta__(module, pairs) do
    update(module, &%{&1 | meta: Map.merge(&1.meta, Map.new(pairs))})
  end

  @doc false
  defmacro __before_compile__(env) do
    env.module
    |> Module.get_attribute(:kepler_watches)
    |> Enum.reverse()
    |> Compiler.compile(env.module)
  end

  defp update(module, fun) do
    case Module.get_attribute(module, :kepler_current) do
      nil -> raise CompileError, message: "this can only be used inside a `watch` block"
      current -> Module.put_attribute(module, :kepler_current, fun.(current))
    end
  end

  defp duration!(opts, key, current) do
    case Keyword.get(opts, key, 0) do
      value when is_integer(value) and value >= 0 ->
        value

      other ->
        Compiler.bail!(
          current,
          "#{key}: must be a non-negative number of milliseconds, got: #{inspect(other)}"
        )
    end
  end

  defp guarantee!(opts, current) do
    case Keyword.keys(opts) -- [:guarantee] do
      [] ->
        :ok

      unknown ->
        Compiler.bail!(
          current,
          "passes #{Enum.map_join(unknown, ", ", &inspect/1)} to `sink`, which only takes " <>
            "`guarantee:`. Debounce belongs on `fire` — `fire immediately, cooldown: ...`"
        )
    end

    case Keyword.get(opts, :guarantee, :best_effort) do
      guarantee when guarantee in [:best_effort, :at_least_once] ->
        guarantee

      other ->
        known = Enum.map_join(Kepler.Watch.guarantees(), ", ", &inspect/1)
        Compiler.bail!(current, "has an unknown guarantee #{inspect(other)}; expected #{known}")
    end
  end

  defp boolean!(opts, key, current) do
    case Keyword.get(opts, key, false) do
      value when is_boolean(value) -> value
      other -> Compiler.bail!(current, "#{key}: must be true or false, got: #{inspect(other)}")
    end
  end
end
