defmodule Kepler.DSL.Compiler do
  @moduledoc false
  # Turns accumulated `watch` declarations into `Kepler.Watch` structs plus the
  # functions their conditions and filters compile to. Everything here runs at
  # compile time, and every failure is a build failure — a watch that silently
  # never fires is worse than one that never ships.

  alias Kepler.CompileError
  alias Kepler.Watch

  @condition_vars [:value, :prev, :delta, :rate]
  @vm_groups [:memory, :scheduler, :system]

  @ctx Macro.var(:ctx, __MODULE__)
  @measurements Macro.var(:measurements, __MODULE__)
  @metadata Macro.var(:metadata, __MODULE__)

  @doc false
  @spec bail!(map() | nil, String.t()) :: no_return()
  def bail!(nil, message) do
    raise CompileError, message: "this can only be used inside a `watch` block (#{message})"
  end

  def bail!(current, message) do
    location = "#{Path.relative_to_cwd(current.file)}:#{current.line}"
    raise CompileError, message: "#{location}: watch #{inspect(current.name)} #{message}"
  end

  # -- sources -----------------------------------------------------------

  @doc false
  def source!(spec, current)

  def source!([telemetry: event], current) when is_list(event) do
    if event != [] and Enum.all?(event, &is_atom/1) do
      {:telemetry, event}
    else
      bail!(current, "has an invalid telemetry event name: #{inspect(event)}")
    end
  end

  def source!([telemetry: event], _current) when is_atom(event), do: {:telemetry, [event]}

  def source!([process: target], current) when is_atom(target) do
    if is_nil(target) do
      bail!(current, "has a nil process target")
    else
      {:process, target}
    end
  end

  def source!([vm: group], _current) when group in @vm_groups, do: {:vm, group}

  def source!([system_monitor: spec], current), do: {:system_monitor, monitor!(spec, current)}

  def source!([supervisor_report: :child_terminated], _current) do
    {:supervisor_report, :child_terminated}
  end

  def source!([supervisor_report: kind], current) do
    bail!(
      current,
      "has an unknown supervisor report #{inspect(kind)}; expected :child_terminated"
    )
  end

  def source!([crash_report: :any], _current), do: {:crash_report, :any}

  def source!([crash_report: kind], current) do
    bail!(current, "has an unknown crash report #{inspect(kind)}; expected :any")
  end

  def source!(spec, current) do
    bail!(
      current,
      "has an unknown source #{inspect(spec)}; expected one of telemetry:, process:, vm:, " <>
        "system_monitor:, supervisor_report:, or crash_report:"
    )
  end

  defp monitor!({type, threshold} = spec, current)
       when is_atom(type) and is_integer(threshold) and threshold > 0 do
    if type in Watch.system_monitor_types(), do: spec, else: unknown_monitor!(type, current)
  end

  defp monitor!(type, current) when is_atom(type) do
    if type in Watch.system_monitor_types(), do: type, else: unknown_monitor!(type, current)
  end

  defp monitor!(spec, current), do: unknown_monitor!(spec, current)

  @spec unknown_monitor!(term(), map()) :: no_return()
  defp unknown_monitor!(spec, current) do
    known = Enum.map_join(Watch.system_monitor_types(), ", ", &inspect/1)
    bail!(current, "has an unknown system monitor #{inspect(spec)}; the VM supports: #{known}")
  end

  # -- entry point -------------------------------------------------------

  @doc false
  def compile(declarations, module) do
    declarations
    |> check_duplicates!()
    |> Enum.map(&validate!/1)
    |> resolve(module)
    |> emit(module)
  end

  defp check_duplicates!(declarations) do
    declarations
    |> Enum.group_by(& &1.name)
    |> Enum.each(fn
      {_name, [_single]} ->
        :ok

      {name, [first | _rest]} ->
        bail!(
          first,
          "#{inspect(name)} is declared twice; watch names are the event ids " <>
            "consumers route on and must be unique"
        )
    end)

    declarations
  end

  # -- per-watch validation ----------------------------------------------

  defp validate!(%{source: nil} = current) do
    bail!(
      current,
      "has no source; add one of `source telemetry:`, `source process:`, `source vm:`, " <>
        "or `source system_monitor:`"
    )
  end

  defp validate!(current) do
    {measure, unit} = measure!(current)

    current
    |> Map.put(:measure, measure)
    |> Map.put(:unit, unit)
    |> check_immediate!()
    |> check_recent!()
    |> check_enrich!()
  end

  defp measure!(%{source: {:telemetry, _event}} = current), do: telemetry_measure!(current)
  defp measure!(%{source: {:process, _target}} = current), do: {gauge!(current, :process), nil}
  defp measure!(%{source: {:vm, group}} = current), do: {gauge!(current, group), nil}

  # System monitors and reports deliver discrete occurrences. There is no
  # number to fold, so there is nothing to measure.
  defp measure!(current) do
    if current.measure do
      bail!(
        current,
        "watches #{describe(current.source)}, which reports occurrences rather than a " <>
          "number; remove the `measure`"
      )
    end

    {nil, nil}
  end

  defp describe({:system_monitor, _spec}), do: "a system monitor"
  defp describe({:supervisor_report, _kind}), do: "supervisor reports"
  defp describe({:crash_report, _kind}), do: "crash reports"

  defp telemetry_measure!(%{measure: nil} = current) do
    bail!(
      current,
      "needs a `measure`; a telemetry event carries several numbers and Kepler will not " <>
        "guess which one you meant"
    )
  end

  defp telemetry_measure!(%{measure: {key, opts}} = current) when is_list(opts) do
    {unit, rest} = Keyword.pop(opts, :unit)

    {%{key: key, aggregate: aggregate!(rest, key, current)}, unit!(unit, current)}
    |> normalize()
  end

  defp telemetry_measure!(%{measure: {key, {aggregate, opts}}} = current)
       when is_atom(aggregate) and is_list(opts) do
    unless aggregate in Watch.aggregates(), do: unknown_aggregate!(aggregate, current)

    {unit, rest} = Keyword.pop(opts, :unit)

    unless rest == [] do
      bail!(current, "has unknown measure options: #{inspect(rest)}")
    end

    normalize({%{key: key, aggregate: aggregate}, unit!(unit, current)})
  end

  defp telemetry_measure!(%{measure: {key, aggregate}} = current) when is_atom(aggregate) do
    unless aggregate in Watch.aggregates() do
      unknown_aggregate!(aggregate, current)
    end

    normalize({%{key: key, aggregate: aggregate}, nil})
  end

  defp telemetry_measure!(%{measure: {_key, other}} = current),
    do: unknown_aggregate!(other, current)

  # `measure :count` and `measure :rate` name the aggregate, not a measurement
  # key, so there is nothing to read out of the event's measurements map.
  defp normalize({%{aggregate: aggregate} = measure, unit}) when aggregate in [:count, :rate] do
    {%{measure | key: nil}, unit}
  end

  defp normalize(result), do: result

  defp aggregate!([], key, _current) when key in [:count, :rate], do: key

  defp aggregate!([], _key, current) do
    bail!(
      current,
      "needs an aggregate; try `measure :#{"duration"}, percentile: 99`, `:average`, or `:sum`"
    )
  end

  defp aggregate!([percentile: p], _key, _current) when is_number(p) and p >= 0 and p <= 100 do
    {:percentile, p}
  end

  defp aggregate!([percentile: p], _key, current) do
    bail!(current, "has a percentile outside 0..100: #{inspect(p)}")
  end

  defp aggregate!(opts, _key, current), do: unknown_aggregate!(opts, current)

  @spec unknown_aggregate!(term(), map()) :: no_return()
  defp unknown_aggregate!(given, current) do
    known = Enum.map_join(Watch.aggregates(), ", ", &inspect/1)

    bail!(
      current,
      "has an unknown aggregate #{inspect(given)}; expected #{known}, or percentile: n"
    )
  end

  defp gauge!(%{measure: nil} = current, group) do
    bail!(current, "needs a `measure`; #{known_measurements(group)}")
  end

  defp gauge!(%{measure: {key, []}} = current, group) when is_atom(key) do
    if key in Watch.measurements(group) do
      %{key: key, aggregate: :gauge}
    else
      bail!(current, "has an unknown measurement #{inspect(key)}; #{known_measurements(group)}")
    end
  end

  defp gauge!(%{measure: {_key, opts}} = current, _group) do
    bail!(
      current,
      "samples a gauge, which has no aggregate to choose; remove #{inspect(opts)}"
    )
  end

  defp known_measurements(group) do
    "available for #{inspect(group)}: " <>
      Enum.map_join(Watch.measurements(group), ", ", &inspect/1)
  end

  defp unit!(nil, _current), do: nil
  defp unit!({from, to} = unit, _current) when is_atom(from) and is_atom(to), do: unit

  defp unit!(other, current) do
    bail!(
      current,
      "has an invalid unit #{inspect(other)}; expected {from, to}, " <>
        "e.g. {:native, :millisecond}"
    )
  end

  defp check_immediate!(%{immediate: true} = current) do
    if Watch.discrete?(current.source) do
      current
    else
      bail!(
        current,
        "uses `fire immediately`, which applies to sources that deliver discrete " <>
          "occurrences — system monitors and reports. Every other source is sampled on " <>
          "the tick and needs a `fire when:` condition"
      )
    end
  end

  defp check_immediate!(%{condition_ast: nil} = current) do
    if Watch.discrete?(current.source), do: %{current | immediate: true}, else: current
  end

  defp check_immediate!(current) do
    if Watch.discrete?(current.source) do
      bail!(
        current,
        "watches #{describe(current.source)}, which either happens or does not; replace " <>
          "the `when:` condition with `fire immediately`"
      )
    else
      current
    end
  end

  defp check_recent!(%{recent: %{size: _size, keys: keys}} = current)
       when keys == :all or is_list(keys),
       do: current

  defp check_recent!(%{recent: nil} = current), do: current

  defp check_recent!(current) do
    bail!(current, "has invalid `recent` keys; expected :all or a list of atoms")
  end

  defp check_enrich!(%{enrich: []} = current), do: current

  # Telemetry enrichment names metadata keys, which are whatever the host emits.
  defp check_enrich!(%{source: {:telemetry, _event}} = current), do: current

  defp check_enrich!(%{source: {kind, _spec}} = current)
       when kind in [:supervisor_report, :crash_report] do
    case Enum.reject(current.enrich, &(&1 in Watch.report_fields())) do
      [] ->
        current

      unknown ->
        bail!(
          current,
          "cannot enrich with #{Enum.map_join(unknown, ", ", &inspect/1)}; a report carries: " <>
            Enum.map_join(Watch.report_fields(), ", ", &inspect/1)
        )
    end
  end

  defp check_enrich!(current) do
    bail!(
      current,
      "uses `enrich`, which applies to telemetry and report sources. A " <>
        "#{elem(current.source, 0)} source is a number sampled on the tick, and there is " <>
        "nothing to enrich it from"
    )
  end

  # -- condition and filter compilation ----------------------------------

  defp resolve(declarations, module) do
    names = MapSet.new(declarations, & &1.name)
    conditional = for d <- declarations, d.condition_ast, into: MapSet.new(), do: d.name
    scope = %{names: names, conditional: conditional}

    declarations
    |> Enum.map(&build(&1, scope, module))
    |> order()
  end

  defp build(declaration, scope, module) do
    {condition, refs} = condition(declaration, scope)
    filter = filter(declaration)

    watch =
      Watch.new(
        name: declaration.name,
        source: declaration.source,
        tier: Watch.tier(declaration.source),
        measure: declaration.measure,
        unit: declaration.unit,
        condition: condition && {module, condition_name(declaration.name)},
        condition_source: declaration.condition_source,
        filter: filter && {module, filter_name(declaration.name)},
        recent: declaration.recent,
        enrich: declaration.enrich,
        severity: declaration.severity,
        sinks: declaration.sinks,
        guarantees: declaration.guarantees,
        sustained: declaration.sustained,
        cooldown: declaration.cooldown,
        notify_resolved: declaration.notify_resolved,
        immediate: declaration.immediate,
        meta: declaration.meta,
        deps: refs.deps,
        requires: refs.requires,
        reads: refs.reads
      )

    %{
      watch: watch,
      condition: condition,
      filter: filter,
      file: declaration.file,
      line: declaration.line
    }
  end

  defp condition(%{condition_ast: nil}, _scope), do: {nil, %{deps: [], requires: [], reads: []}}

  defp condition(declaration, scope) do
    {ast, refs} =
      Macro.postwalk(declaration.condition_ast, %{deps: [], requires: [], reads: []}, fn node,
                                                                                         acc ->
        condition_node(node, acc, declaration, scope)
      end)

    {ast, Map.new(refs, fn {key, names} -> {key, names |> Enum.reverse() |> Enum.uniq()} end)}
  end

  defp condition_node({:watch, _meta, [dep]}, refs, declaration, scope) when is_atom(dep) do
    declared!(dep, declaration, scope)
    {context_call(:value, dep), refs |> track(:deps, dep) |> track(:reads, dep)}
  end

  defp condition_node({:met?, _meta, [dep]}, refs, declaration, scope) when is_atom(dep) do
    conditional!(dep, declaration, scope)
    {context_call(:met?, dep), refs |> track(:deps, dep) |> track(:requires, dep)}
  end

  defp condition_node({:firing?, _meta, [dep]}, refs, declaration, scope) when is_atom(dep) do
    declared!(dep, declaration, scope)
    {context_call(:firing?, dep), track(refs, :deps, dep)}
  end

  defp condition_node({name, _meta, ctx} = node, acc, declaration, scope)
       when is_atom(name) and is_atom(ctx) do
    variable(name, node, acc, declaration, scope)
  end

  defp condition_node(node, acc, _declaration, _scope), do: {node, acc}

  defp track(refs, key, name), do: Map.update!(refs, key, &[name | &1])

  defp variable(name, _node, acc, _declaration, _scope) when name in @condition_vars do
    {field(@ctx, name), acc}
  end

  defp variable(name, _node, refs, declaration, scope) do
    cond do
      MapSet.member?(scope.conditional, name) ->
        {context_call(:met?, name), refs |> track(:deps, name) |> track(:requires, name)}

      MapSet.member?(scope.names, name) ->
        bail!(
          declaration,
          "refers to #{inspect(name)}, which has no `fire when:` clause and so has no " <>
            "condition to read; use `watch(#{inspect(name)})` for its value instead"
        )

      true ->
        unknown!(name, declaration, scope)
    end
  end

  defp filter(%{filter_ast: nil}), do: nil

  defp filter(declaration) do
    Macro.postwalk(declaration.filter_ast, fn
      {:measurements, _meta, ctx} when is_atom(ctx) ->
        @measurements

      {name, _meta, ctx} when name in [:metadata, :meta] and is_atom(ctx) ->
        @metadata

      {name, _meta, ctx} = node when is_atom(name) and is_atom(ctx) ->
        unknown_filter!(node, declaration)

      node ->
        node
    end)
  end

  @spec unknown_filter!(Macro.t(), map()) :: no_return()
  defp unknown_filter!({name, _meta, _ctx}, declaration) do
    bail!(
      declaration,
      "uses unknown identifier `#{name}` in its filter; only `measurements` and `metadata` " <>
        "are available there"
    )
  end

  defp declared!(dep, declaration, scope) do
    unless MapSet.member?(scope.names, dep), do: unknown!(dep, declaration, scope)
  end

  defp conditional!(dep, declaration, scope) do
    declared!(dep, declaration, scope)

    unless MapSet.member?(scope.conditional, dep) do
      bail!(
        declaration,
        "reads the condition of #{inspect(dep)}, which has no `fire when:` clause; " <>
          "use `watch(#{inspect(dep)})` for its value instead"
      )
    end
  end

  @spec unknown!(atom(), map(), map()) :: no_return()
  defp unknown!(name, declaration, scope) do
    available =
      (@condition_vars ++ Enum.sort(scope.names))
      |> Enum.map_join(", ", &"`#{&1}`")

    bail!(
      declaration,
      "uses unknown identifier `#{name}` in its condition; available here: #{available}"
    )
  end

  defp field(var, name), do: {{:., [], [var, name]}, [no_parens: true], []}

  defp context_call(fun, dep) do
    {{:., [], [Kepler.Context, fun]}, [], [@ctx, dep]}
  end

  # -- ordering ----------------------------------------------------------

  # Conditions that read other conditions must run after them, so the whole
  # tick sees one consistent set of results. A cycle has no such order and is
  # rejected rather than resolved arbitrarily.
  defp order(built) do
    by_name = Map.new(built, &{&1.watch.name, &1})

    {sorted, _seen} =
      Enum.reduce(built, {[], MapSet.new()}, fn entry, acc ->
        visit(entry.watch.name, by_name, acc, [])
      end)

    Enum.reverse(sorted)
  end

  defp visit(name, by_name, {sorted, seen}, path) do
    cond do
      name in path -> cycle!(name, path, by_name)
      MapSet.member?(seen, name) -> {sorted, seen}
      true -> descend(name, by_name, {sorted, seen}, path)
    end
  end

  defp descend(name, by_name, acc, path) do
    entry = Map.fetch!(by_name, name)

    {sorted, seen} =
      Enum.reduce(entry.watch.requires, acc, &visit(&1, by_name, &2, [name | path]))

    {[entry | sorted], MapSet.put(seen, name)}
  end

  @spec cycle!(atom(), [atom()], map()) :: no_return()
  defp cycle!(name, path, by_name) do
    loop = path |> Enum.take_while(&(&1 != name)) |> Enum.reverse()
    chain = Enum.map_join([name | loop] ++ [name], " -> ", &inspect/1)
    entry = Map.fetch!(by_name, name)

    bail!(
      %{name: name, file: entry.file, line: entry.line},
      "is part of a condition cycle: #{chain}. Conditions are evaluated once per tick in " <>
        "dependency order, and a cycle has no such order"
    )
  end

  # -- code generation ---------------------------------------------------

  defp emit(built, _module) do
    watches = Enum.map(built, & &1.watch)
    functions = Enum.flat_map(built, &definitions/1)

    quote do
      @doc false
      @impl Kepler
      def __kepler_watches__, do: unquote(Macro.escape(watches))

      unquote_splicing(functions)
    end
  end

  defp definitions(%{watch: watch, condition: condition, filter: filter}) do
    Enum.reject(
      [
        condition && condition_def(watch.name, condition),
        filter && filter_def(watch.name, filter)
      ],
      &is_nil/1
    )
  end

  defp condition_def(name, body) do
    quote do
      @doc false
      def unquote(condition_name(name))(unquote(@ctx)) do
        _ = unquote(@ctx)
        unquote(body)
      end
    end
  end

  defp filter_def(name, body) do
    quote do
      @doc false
      def unquote(filter_name(name))(unquote(@measurements), unquote(@metadata)) do
        _ = unquote(@measurements)
        _ = unquote(@metadata)
        unquote(body)
      end
    end
  end

  defp condition_name(name), do: :"__kepler_condition_#{name}__"
  defp filter_name(name), do: :"__kepler_filter_#{name}__"
end
