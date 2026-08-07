defmodule Kepler.Source.Report do
  @moduledoc """
  Tier 0: crash and supervisor reports, enriched with what OTP already captured.

  This is the case for being inside the VM. A crash event carrying the dying
  process's state, its last message, its stacktrace, its ancestors, and the
  request context it was holding is not assemblable from outside the BEAM — no
  scrape interval and no log line reconstructs it.

      watch :process_crash do
        source crash_report: :any
        enrich [:stacktrace, :process_state, :last_message, :request_context]
        severity :error
        fire immediately, cooldown: :timer.minutes(1)
      end

      watch :child_terminated do
        source supervisor_report: :child_terminated
        enrich [:supervisor, :child_id, :reason, :pid]
        fire immediately
      end

  ## What you can actually get

  > #### The process is already dead {: .warning}
  >
  > By the time a report arrives there is nothing left to introspect —
  > `Process.info/2` on the pid returns `nil`. Enrichment reads what OTP
  > captured *at crash time*, so what is available depends on what crashed.

  | Crashed thing | What the report carries |
  | --- | --- |
  | A `GenServer`, `gen_statem`, or `gen_event` | Reason, stacktrace, **state**, **last message**, plus everything below |
  | Any `proc_lib` process (`Task`, `Agent`, supervised children) | Reason, stacktrace, initial call, ancestors, message queue, dictionary |
  | A bare `spawn` | Nothing — bare processes produce no report at all |

  ### `:request_context`

  The one field Kepler cannot supply for you. A log event carries the metadata
  of the process that logged it, so `:request_context` is whatever your
  application put in `Logger.metadata/1` on the process that died, with
  `:logger`'s own bookkeeping keys removed.

  That means user and request attribution works **only if you propagate context
  into spawned processes**. Kepler can read `Logger.metadata`; it cannot make
  your application set it. If your `Task`s do not inherit request context
  today, this field will be empty and no amount of library will fix it —
  that is an application discipline problem, and worth finding out about before
  you build on it.

  ## SASL reports are off by default

  Elixir disables SASL reports, which filters `proc_lib` crash reports and all
  supervisor reports out before any handler sees them. What still works:

  | | Default config | With `handle_sasl_reports: true` |
  | --- | --- | --- |
  | `crash_report: :any` | OTP behaviours only — but these are the rich ones | Every `proc_lib` process, including plain `Task`s |
  | `supervisor_report:` | **Never fires** | Every child termination |

  Kepler warns at boot when you declare a watch this affects. To see
  everything:

      config :logger, handle_sasl_reports: true

  ## Deduplication

  One `GenServer` crash under a supervisor produces three reports: a
  `gen_server` terminate report, a `proc_lib` crash report, and a supervisor
  `child_terminated` report. A `crash_report: :any` watch would otherwise fire
  twice for one crash.

  Kepler fires on the **first** report for a given pid and suppresses the rest
  for a short window. The first is also the richest — the behaviour's own
  report is the one carrying state and last message. `supervisor_report:`
  matches exactly one report kind and is never deduplicated, so a watch on
  supervisor churn still sees every restart.

  ## Cost

  A `:logger` filter that pattern-matches the report label, and nothing else
  until something crashes. If nothing in your system is dying, this costs a
  failed match per log event.
  """

  require Logger

  alias Kepler.Poller
  alias Kepler.RingBuffer

  @crash_labels [
    {:gen_event, :terminate},
    {:gen_server, :terminate},
    {:gen_statem, :terminate},
    {:proc_lib, :crash}
  ]

  @supervisor_labels [{:supervisor, :child_terminated}]

  @handler_id :kepler_reports

  # Long enough to span the three reports one crash produces, short enough that
  # a process crashing in a restart loop still reports each time round.
  @dedup_ms 2_000
  @dedup_limit 1_000

  # `:logger`'s own bookkeeping. Everything else in a log event's metadata came
  # from the host application.
  @logger_keys [
    :crash_reason,
    :domain,
    :elixir_translation,
    :error_logger,
    :file,
    :function,
    :gl,
    :line,
    :logger_formatter,
    :mfa,
    :module,
    :pid,
    :report_cb,
    :time
  ]

  @typedoc "One watch's interest in a report kind."
  @type route :: %{name: atom(), enrich: [atom()], ring: RingBuffer.t() | nil}

  @doc """
  Installs the `:logger` handler for the given routes.

  `routes` maps each report label to the watches interested in it. Returns
  `:ignore` when no watch asked for reports, so applications that do not use
  this source never add a handler.
  """
  @spec install(%{atom() => [route()]}) :: {:ok, :ets.table()} | :ignore
  def install(routes) when map_size(routes) == 0, do: :ignore

  def install(routes) do
    dedup = :ets.new(:kepler_report_dedup, [:set, :public, write_concurrency: true])
    labels = labels_for(routes)

    warn_about_sasl(labels)
    :logger.remove_handler(@handler_id)

    :ok =
      :logger.add_handler(@handler_id, __MODULE__, %{
        level: :all,
        filter_default: :stop,
        filters: [kepler: {&__MODULE__.filter/2, labels}],
        config: %{routes: routes, dedup: dedup}
      })

    {:ok, dedup}
  end

  @doc """
  Whether the VM is delivering SASL reports to handlers.

  Elixir disables them by default, which filters out `proc_lib` crash reports
  and every supervisor report before any handler sees them.
  """
  @spec sasl_reports?() :: boolean()
  def sasl_reports? do
    %{filters: filters} = :logger.get_primary_config()

    not Enum.any?(filters, fn
      {_id, {_fun, {:stop, :sub, [:otp, :sasl]}}} -> true
      _other -> false
    end)
  end

  @doc "Removes the handler. Safe to call when it was never installed."
  @spec uninstall() :: :ok
  def uninstall do
    :logger.remove_handler(@handler_id)
    :ok
  end

  @doc false
  # Runs for every log event in the system, so it fails fast on anything that
  # is not a report Kepler was asked about.
  @spec filter(:logger.log_event(), [tuple()]) :: :logger.log_event() | :ignore
  def filter(%{msg: {:report, %{label: label}}} = event, labels) do
    if label in labels, do: event, else: :ignore
  end

  def filter(_event, _labels), do: :ignore

  @doc false
  @spec log(:logger.log_event(), :logger.handler_config()) :: :ok
  def log(%{msg: {:report, report}} = event, %{config: config}) do
    dispatch(report, event, config)
  rescue
    # A logger handler that raises is removed by :logger, permanently and
    # silently. Host reports are arbitrary terms, so this is a real boundary.
    exception ->
      :logger.remove_handler(@handler_id)
      reraise exception, __STACKTRACE__
  end

  def log(_event, _config), do: :ok

  defp dispatch(%{label: label} = report, event, config) do
    case Map.get(config.routes, label) do
      nil -> :ok
      routes -> maybe_fire(label, routes, report, event, config)
    end
  end

  defp maybe_fire(label, routes, report, event, config) do
    pid = Map.get(event.meta, :pid)

    cond do
      kepler_process?(pid) -> :ok
      label in @supervisor_labels -> fire(routes, report, event)
      first_for_pid?(config.dedup, pid) -> fire(routes, report, event)
      true -> :ok
    end
  end

  defp fire(routes, report, event) do
    fields = extract(report, event)

    Enum.each(routes, fn route ->
      enriched = take(fields, route.enrich)

      Poller.occurred(route.name, %{
        detail: %{label: label_name(report.label), reason: Map.get(fields, :reason)},
        enriched: enriched
      })
    end)
  end

  defp take(fields, []), do: fields
  defp take(fields, keys), do: Map.take(fields, keys)

  defp label_name({a, b}), do: "#{a}.#{b}"

  # -- extraction --------------------------------------------------------

  # A behaviour's own terminate report: the richest of the three, and the one
  # carrying state and the last message received.
  defp extract(%{label: {behaviour, :terminate}} = report, event)
       when behaviour in [:gen_server, :gen_statem, :gen_event] do
    {reason, stacktrace} = split_reason(Map.get(report, :reason))

    %{
      pid: Map.get(event.meta, :pid),
      registered_name: registered_name(Map.get(report, :name)),
      label: Map.get(report, :process_label),
      reason: reason,
      stacktrace: stacktrace,
      process_state: Map.get(report, :state),
      last_message: Map.get(report, :last_message),
      request_context: request_context(event)
    }
    |> prune()
  end

  defp extract(%{label: {:proc_lib, :crash}, report: [crash | _neighbours]}, event) do
    {class, reason, stacktrace} = error_info(crash)

    %{
      pid: property(crash, :pid) || Map.get(event.meta, :pid),
      registered_name: property(crash, :registered_name),
      label: property(crash, :process_label),
      initial_call: property(crash, :initial_call),
      ancestors: property(crash, :ancestors),
      message_queue_len: property(crash, :message_queue_len),
      messages: property(crash, :messages),
      reason: reason && {class, reason},
      stacktrace: stacktrace,
      request_context: request_context(event)
    }
    |> prune()
  end

  defp extract(%{label: {:supervisor, :child_terminated}, report: report}, event) do
    offender = property(report, :offender) || []

    %{
      supervisor: property(report, :supervisor),
      reason: property(report, :reason),
      pid: property(offender, :pid),
      child_id: property(offender, :id),
      initial_call: property(offender, :mfargs),
      request_context: request_context(event)
    }
    |> prune()
  end

  defp extract(_report, event), do: prune(%{request_context: request_context(event)})

  # A behaviour reports its exit as `{reason, stacktrace}`, so the two are
  # separated here rather than shipped as one opaque tuple. The shape check
  # keeps a legitimate `{:badmatch, [1, 2]}` reason from being mistaken for one.
  defp split_reason({reason, [frame | _rest] = stacktrace})
       when is_tuple(frame) and tuple_size(frame) in 3..4 do
    {reason, stacktrace}
  end

  defp split_reason(reason), do: {reason, nil}

  # `name` is the pid itself when the process was never registered, which is
  # already reported as `:pid`.
  defp registered_name(name) when is_pid(name), do: nil
  defp registered_name(name), do: name

  defp error_info(crash) do
    case property(crash, :error_info) do
      {class, reason, stacktrace} -> {class, reason, stacktrace}
      _other -> {nil, nil, nil}
    end
  end

  defp request_context(event) do
    event
    |> Map.get(:meta, %{})
    |> Map.drop(@logger_keys)
    |> presence()
  end

  defp property(list, key) when is_list(list) do
    case List.keyfind(list, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp property(_other, _key), do: nil

  defp presence(empty) when empty == %{}, do: nil
  defp presence(value), do: value

  # Absent rather than null, so a consumer reading `context.enriched` sees only
  # fields that were genuinely captured.
  defp prune(fields) do
    fields
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # -- deduplication -----------------------------------------------------

  defp first_for_pid?(_dedup, nil), do: true

  defp first_for_pid?(dedup, pid) do
    now = System.monotonic_time(:millisecond)

    if :ets.insert_new(dedup, {pid, now}) do
      prune_dedup(dedup, now)
      true
    else
      refresh(dedup, pid, now)
    end
  end

  defp refresh(dedup, pid, now) do
    case :ets.lookup(dedup, pid) do
      [{^pid, at}] when now - at < @dedup_ms ->
        false

      _stale ->
        :ets.insert(dedup, {pid, now})
        true
    end
  end

  # Crashes are rare, so this is a cheap size check that almost never sweeps.
  defp prune_dedup(dedup, now) do
    if :ets.info(dedup, :size) > @dedup_limit do
      :ets.select_delete(dedup, [{{:_, :"$1"}, [{:<, :"$1", now - @dedup_ms}], [true]}])
    end
  end

  defp kepler_process?(nil), do: false

  defp kepler_process?(pid) do
    Enum.any?([Kepler.Poller, Kepler.Emitter, Kepler.Registry], &(Process.whereis(&1) == pid))
  end

  defp labels_for(routes), do: Map.keys(routes)

  # Without SASL reports, supervisor reports never reach a handler and crash
  # coverage narrows to OTP behaviours. Both are recoverable with one line of
  # config, so say so rather than let the watches look broken.
  defp warn_about_sasl(labels) do
    unless sasl_reports?() do
      degraded =
        [
          Enum.any?(labels, &(&1 in @supervisor_labels)) &&
            "supervisor reports will never arrive",
          Enum.any?(labels, &(&1 in @crash_labels)) &&
            "crash reports will only cover OTP behaviours, not plain proc_lib processes"
        ]
        |> Enum.filter(&is_binary/1)

      if degraded != [] do
        Logger.warning(
          "[kepler] SASL reports are disabled, so #{Enum.join(degraded, " and ")}. " <>
            "Add `config :logger, handle_sasl_reports: true` to see them."
        )
      end
    end
  end

  @doc false
  @spec labels_for_source(Kepler.Watch.source()) :: [tuple()]
  def labels_for_source({:crash_report, :any}), do: @crash_labels
  def labels_for_source({:supervisor_report, :child_terminated}), do: @supervisor_labels
  def labels_for_source(_source), do: []
end
