defmodule Kepler.Watch do
  @moduledoc """
  A single compiled `watch` declaration.

  This is the runtime shape of what you wrote in a `Kepler` module. You do not
  build one by hand; the DSL produces them and `c:Kepler.__kepler_watches__/0`
  returns them, in dependency order.

  Reading one is the fastest way to see what a declaration actually cost:
  `:tier` says which signal tier it uses, and the sampling and hot-path notes
  in `Kepler` explain what each tier is charged.
  """

  @measurements %{
    process: [
      :alive,
      :heap_size,
      :memory,
      :message_queue_len,
      :reductions,
      :stack_size,
      :total_heap_size
    ],
    memory: [
      :atom,
      :atom_used,
      :binary,
      :code,
      :ets,
      :processes,
      :processes_used,
      :system,
      :total
    ],
    system: [:atom_count, :port_count, :process_count, :reductions, :run_queue],
    scheduler: [:utilization]
  }

  @aggregates [:count, :rate, :sum, :average]

  @severities [:info, :warning, :error, :critical]

  @guarantees [:best_effort, :at_least_once]

  # What a crash or supervisor report can be asked to carry. Everything here is
  # already in the report OTP hands us, so enriching from it is free.
  @report_fields [
    :ancestors,
    :child_id,
    :initial_call,
    :label,
    :last_message,
    :message_queue_len,
    :messages,
    :pid,
    :process_state,
    :reason,
    :registered_name,
    :request_context,
    :stacktrace,
    :supervisor
  ]

  @system_monitor_types [:busy_dist_port, :busy_port, :large_heap, :long_gc, :long_schedule]

  @enforce_keys [:name, :source, :tier]
  defstruct [
    :name,
    :source,
    :tier,
    :measure,
    :unit,
    :condition,
    :condition_source,
    :filter,
    :recent,
    severity: :warning,
    sinks: :all,
    guarantees: %{},
    enrich: [],
    sustained: 0,
    cooldown: 0,
    notify_resolved: false,
    immediate: false,
    meta: %{},
    deps: [],
    requires: [],
    reads: []
  ]

  @typedoc "Where a watch's occurrences come from."
  @type source ::
          {:telemetry, [atom()]}
          | {:process, atom() | pid()}
          | {:vm, :memory | :system | :scheduler}
          | {:system_monitor, atom() | {atom(), pos_integer()}}
          | {:supervisor_report, :child_terminated}
          | {:crash_report, :any}

  @typedoc "How loudly a consumer should react. Always present on an event."
  @type severity :: :info | :warning | :error | :critical

  @typedoc "Delivery semantics. Only `:best_effort` is implemented."
  @type guarantee :: :best_effort | :at_least_once

  @typedoc "How raw observations are folded into a single number per tick."
  @type aggregate :: :count | :rate | :sum | :average | :gauge | {:percentile, number()}

  @type t :: %__MODULE__{
          name: atom(),
          source: source(),
          tier: 0..2,
          measure: %{key: atom() | nil, aggregate: aggregate()} | nil,
          unit: {System.time_unit(), System.time_unit()} | nil,
          condition: {module(), atom()} | nil,
          condition_source: String.t() | nil,
          filter: {module(), atom()} | nil,
          recent: %{size: pos_integer(), keys: :all | [atom()]} | nil,
          severity: severity(),
          sinks: :all | [atom()],
          guarantees: %{atom() => guarantee()},
          enrich: [atom()],
          sustained: non_neg_integer(),
          cooldown: non_neg_integer(),
          notify_resolved: boolean(),
          immediate: boolean(),
          meta: map(),
          deps: [atom()],
          requires: [atom()],
          reads: [atom()]
        }

  @doc "Builds a watch from already-validated fields."
  @spec new(keyword() | map()) :: t()
  def new(fields), do: struct!(__MODULE__, fields)

  @doc """
  The measurement keys a source accepts.

  Used by the DSL to reject `measure :vibes` at compile time rather than
  letting it sample `nil` forever.
  """
  @spec measurements(atom()) :: [atom()]
  def measurements(group), do: Map.get(@measurements, group, [])

  @doc "Named aggregates a telemetry measurement can use, excluding percentiles."
  @spec aggregates() :: [atom()]
  def aggregates, do: @aggregates

  @doc "Severities a watch may declare, quietest first."
  @spec severities() :: [severity()]
  def severities, do: @severities

  @doc "Delivery guarantees a watch may ask a sink for."
  @spec guarantees() :: [guarantee()]
  def guarantees, do: @guarantees

  @doc """
  Fields a report source can be asked to `enrich` with.

  These come out of the report OTP already assembled — by the time it arrives
  the process is gone, so there is nothing to introspect and everything worth
  having was captured at crash time.
  """
  @spec report_fields() :: [atom()]
  def report_fields, do: @report_fields

  @doc "Whether a source produces discrete occurrences rather than a number per tick."
  @spec discrete?(source()) :: boolean()
  def discrete?({:system_monitor, _spec}), do: true
  def discrete?({:supervisor_report, _spec}), do: true
  def discrete?({:crash_report, _spec}), do: true
  def discrete?(_source), do: false

  @doc "System monitor conditions the VM can enforce on Kepler's behalf."
  @spec system_monitor_types() :: [atom()]
  def system_monitor_types, do: @system_monitor_types

  @doc """
  The signal tier a source belongs to.

  Tier 0 is enforced by the VM and costs nothing until it trips. Tier 1 is a
  telemetry handler doing an atomic increment. Tier 2 is work done on the tick.
  """
  @spec tier(source()) :: 0..2
  def tier({:system_monitor, _spec}), do: 0
  def tier({:supervisor_report, _spec}), do: 0
  def tier({:crash_report, _spec}), do: 0
  def tier({:telemetry, _event}), do: 1
  def tier({:process, _target}), do: 2
  def tier({:vm, _group}), do: 2

  @doc """
  How many `:counters` slots this watch's aggregate needs, or `nil` if it does
  not use counters.

  Percentiles need the full histogram; everything else needs one or two words.
  """
  @spec counter_slots(t()) :: pos_integer() | nil
  def counter_slots(%__MODULE__{source: {:telemetry, _}, measure: %{aggregate: aggregate}}) do
    case aggregate do
      {:percentile, _p} -> Kepler.Histogram.slots()
      :average -> 2
      _other -> 1
    end
  end

  def counter_slots(%__MODULE__{}), do: nil

  @doc "Human-readable name for an aggregate, for the event payload."
  @spec aggregate_name(aggregate()) :: String.t()
  def aggregate_name({:percentile, p}), do: "p#{p}"
  def aggregate_name(aggregate), do: Atom.to_string(aggregate)
end
