defmodule Kepler.Config do
  @moduledoc """
  Reads and validates Kepler's application environment.

  Everything is validated at boot and invalid configuration raises, because the
  failure mode this prevents — a Kepler that runs happily and delivers nowhere
  — is the one you would not notice until you needed it.

      config :kepler,
        watches: MyApp.Watches,
        sinks: [{Kepler.Sink.Webhook, url: System.fetch_env!("KEPLER_WEBHOOK_URL")}]

  ## Keys

    * `:enabled` — set to `false` to start the supervision tree without
      installing anything. Defaults to `true`.
    * `:watches` — a module using `Kepler`, or a list of them.
    * `:sinks` — a keyword list of `name: spec`, where spec is a
      `t:Kepler.Sink.spec/0`. Watches route to sinks by name. An empty list logs
      a warning at boot: watches with no sink evaluate and then discard.
    * `:tick` — milliseconds between evaluation passes. Defaults to `1_000`.
      Below `100` is refused; that is a poller, not a profiler.
    * `:buffer` — emitter limits. `:max_size` (default `500`), `:drop`
      (`:oldest` or `:newest`, default `:oldest`), `:max_in_flight` (default
      `4`), and `:delivery_timeout` (default `15_000` ms), after which a sink
      that has stopped responding is killed rather than holding an in-flight
      slot forever.
    * `:budget` — self-limiting. `:share` is the fraction of one node's compute
      Kepler may use before shedding, default `0.01`. `:shed_after` and
      `:restore_after` are how many consecutive ticks over or under the limit
      it takes to act, defaulting to `3` and `10`. `:max_tick` caps the
      slowed-down interval, default 30 seconds. Set `share: :infinity` to
      disable shedding.
    * `:system_monitor` — `:takeover` decides what to do when something else
      already holds the node's single system monitor. Defaults to `false`,
      which yields and logs rather than stomping `:observer` or `:recon`.
  """

  require Logger

  @enforce_keys [:enabled, :watches, :sinks, :tick, :buffer, :budget, :system_monitor]
  defstruct [:enabled, :watches, :sinks, :tick, :buffer, :budget, :system_monitor]

  @type t :: %__MODULE__{
          enabled: boolean(),
          watches: [module()],
          sinks: keyword(Kepler.Sink.spec()),
          tick: pos_integer(),
          buffer: %{
            max_size: pos_integer(),
            drop: :oldest | :newest,
            max_in_flight: pos_integer(),
            delivery_timeout: pos_integer()
          },
          budget: %{
            share: float() | :infinity,
            shed_after: pos_integer(),
            restore_after: pos_integer(),
            max_tick: pos_integer()
          },
          system_monitor: %{takeover: boolean()}
        }

  @min_tick 100

  @doc """
  Builds a validated config from the application environment.

  `overrides` take precedence, which is how tests start Kepler with a specific
  setup without touching global state.
  """
  @spec load(keyword()) :: t()
  def load(overrides \\ []) do
    env = Keyword.merge(Application.get_all_env(:kepler), overrides)

    config = %__MODULE__{
      enabled: boolean!(env, :enabled, true),
      watches: watches!(env),
      sinks: sinks!(env),
      tick: tick!(env),
      buffer: buffer!(env),
      budget: budget!(env),
      system_monitor: %{takeover: boolean!(env, :takeover, false, :system_monitor)}
    }

    check_routes!(config)
    warn_if_undeliverable(config)
    config
  end

  # A watch routed to a sink that does not exist would evaluate forever and
  # deliver nowhere, which is precisely the failure this module exists to catch.
  defp check_routes!(%__MODULE__{sinks: []}), do: :ok

  defp check_routes!(config) do
    configured = MapSet.new(config.sinks, fn {name, _spec} -> name end)

    for module <- config.watches,
        watch <- module.__kepler_watches__(),
        watch.sinks != :all,
        name <- watch.sinks,
        not MapSet.member?(configured, name) do
      raise ArgumentError,
            "watch #{inspect(watch.name)} routes to sink #{inspect(name)}, which is not " <>
              "configured. Known sinks: #{Enum.map_join(configured, ", ", &inspect/1)}"
    end

    :ok
  end

  defp watches!(env) do
    env
    |> Keyword.get(:watches, [])
    |> List.wrap()
    |> Enum.map(&validate_module!/1)
  end

  defp validate_module!(module) when is_atom(module) do
    Code.ensure_loaded(module)

    if function_exported?(module, :__kepler_watches__, 0) do
      module
    else
      raise ArgumentError,
            "config :kepler, watches: #{inspect(module)} — that module does not `use Kepler`"
    end
  end

  defp validate_module!(other) do
    raise ArgumentError, "config :kepler, watches: expected a module, got #{inspect(other)}"
  end

  defp sinks!(env) do
    case Keyword.get(env, :sinks, []) do
      sinks when is_list(sinks) ->
        validate_named!(sinks)

      other ->
        raise ArgumentError,
              "config :kepler, sinks: expected a keyword list of name: spec, got #{inspect(other)}"
    end
  end

  # Module names are atoms, so a bare list of sink modules is indistinguishable
  # from a keyword list. Say what is wrong rather than treating
  # `Kepler.Sink.Webhook` as a sink name.
  defp validate_named!(sinks) do
    Enum.each(sinks, fn
      {name, _spec} when is_atom(name) ->
        if String.starts_with?(Atom.to_string(name), "Elixir.") do
          raise ArgumentError,
                "config :kepler, sinks: must be named, as " <>
                  "`[ops: {Kepler.Sink.Webhook, url: ...}]`. Got #{inspect(name)}, which " <>
                  "names a module where a sink name belongs."
        end

      other ->
        raise ArgumentError,
              "config :kepler, sinks: expected `name: spec` entries, got #{inspect(other)}"
    end)

    sinks
  end

  defp tick!(env) do
    case Keyword.get(env, :tick, 1_000) do
      tick when is_integer(tick) and tick >= @min_tick ->
        tick

      other ->
        raise ArgumentError,
              "config :kepler, tick: expected at least #{@min_tick} ms, got #{inspect(other)}"
    end
  end

  defp buffer!(env) do
    opts = Keyword.get(env, :buffer, [])

    %{
      max_size: positive!(opts, :max_size, 500, :buffer),
      max_in_flight: positive!(opts, :max_in_flight, 4, :buffer),
      delivery_timeout: positive!(opts, :delivery_timeout, 15_000, :buffer),
      drop: drop!(opts)
    }
  end

  defp drop!(opts) do
    case Keyword.get(opts, :drop, :oldest) do
      policy when policy in [:oldest, :newest] ->
        policy

      other ->
        raise ArgumentError,
              "config :kepler, buffer: [drop: ...] expected :oldest or :newest, got #{inspect(other)}"
    end
  end

  defp budget!(env) do
    opts = Keyword.get(env, :budget, [])

    %{
      share: share!(opts),
      shed_after: positive!(opts, :shed_after, 3, :budget),
      restore_after: positive!(opts, :restore_after, 10, :budget),
      max_tick: positive!(opts, :max_tick, 30_000, :budget)
    }
  end

  defp share!(opts) do
    case Keyword.get(opts, :share, 0.01) do
      :infinity -> :infinity
      share when is_number(share) and share > 0 -> share / 1
      other -> raise ArgumentError, "config :kepler, budget: [share: ...] got #{inspect(other)}"
    end
  end

  defp positive!(opts, key, default, group) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value > 0 ->
        value

      other ->
        raise ArgumentError,
              "config :kepler, #{group}: [#{key}: ...] expected a positive integer, " <>
                "got #{inspect(other)}"
    end
  end

  defp boolean!(env, key, default, group \\ nil) do
    opts = if group, do: Keyword.get(env, group, []), else: env

    case Keyword.get(opts, key, default) do
      value when is_boolean(value) ->
        value

      other ->
        raise ArgumentError, "config :kepler, #{key}: expected a boolean, got #{inspect(other)}"
    end
  end

  defp warn_if_undeliverable(%__MODULE__{enabled: true, sinks: [], watches: [_ | _]}) do
    Logger.warning(
      "[kepler] watches are configured but no sinks are; every event will be evaluated " <>
        "and then discarded. Add `config :kepler, sinks: [...]`."
    )
  end

  defp warn_if_undeliverable(_config), do: :ok
end
