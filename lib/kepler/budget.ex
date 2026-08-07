defmodule Kepler.Budget do
  @moduledoc """
  Kepler measuring its own cost, and shedding work when it exceeds it.

  A library that asks to be left on in production permanently owes you a
  number. This is that number: the fraction of one node's compute capacity
  Kepler's evaluation pass consumed, measured directly rather than estimated.

      Kepler.status().budget
      #=> %{share: 0.0008, level: 0, reductions_per_second: 4_120, ...}

  ## What is measured

  `:share` is `tick duration / (window x schedulers)` — the poller's wall time
  as a fraction of the compute the node had available over the same window.
  It is measured with a monotonic clock around the evaluation pass, so it is
  a real observation, not a model.

  `:reductions_per_second` covers Kepler's processes as a whole, including
  delivery. Reductions are exact and per-process, so reading them costs
  nothing and disturbs nothing.

  Neither number includes the telemetry handlers, because those run on your
  processes and are one atomic increment each. That is the point of the
  design: the cost that scales with your traffic is the cost that is too small
  to measure.

  ## Shedding

  Going over budget for `:shed_after` consecutive ticks raises the shed level;
  staying under for `:restore_after` lowers it again. The hysteresis matters —
  shedding on a single slow tick would make Kepler flap alongside whatever
  made the node slow.

  | Level | Effect |
  | --- | --- |
  | 0 | Everything runs. |
  | 1 | Tier 2 sampling (`process:`, `vm:`) runs on one tick in four. |
  | 2 | Level 1, and the tick interval is multiplied by four, up to `:max_tick`. |

  Tiers 0 and 1 are never shed. A system monitor costs nothing until it trips,
  and a telemetry counter costs nothing to leave incrementing — turning either
  off would save nothing and lose data.
  """

  @enforce_keys [:limit, :shed_after, :restore_after, :max_tick, :schedulers]
  defstruct [
    :limit,
    :shed_after,
    :restore_after,
    :max_tick,
    :schedulers,
    level: 0,
    over: 0,
    under: 0,
    share: 0.0,
    reductions: 0,
    reductions_per_second: 0.0,
    ticks: 0
  ]

  @type t :: %__MODULE__{
          limit: float() | :infinity,
          shed_after: pos_integer(),
          restore_after: pos_integer(),
          max_tick: pos_integer(),
          schedulers: pos_integer(),
          level: 0..2,
          over: non_neg_integer(),
          under: non_neg_integer(),
          share: float(),
          reductions: non_neg_integer(),
          reductions_per_second: float(),
          ticks: non_neg_integer()
        }

  @doc "Builds a budget from the `:budget` config group."
  @spec new(map()) :: t()
  def new(opts) do
    %__MODULE__{
      limit: opts.share,
      shed_after: opts.shed_after,
      restore_after: opts.restore_after,
      max_tick: opts.max_tick,
      schedulers: :erlang.system_info(:schedulers_online)
    }
  end

  @doc """
  Records what the last tick cost and decides whether to shed.

  `duration_us` is how long the evaluation pass took, `window_us` how long the
  window it covered was, and `reductions` Kepler's total reductions to date
  across its own processes.
  """
  @spec observe(t(), non_neg_integer(), pos_integer(), non_neg_integer()) :: t()
  def observe(budget, duration_us, window_us, reductions) do
    share = duration_us / (window_us * budget.schedulers)

    %{
      budget
      | share: share,
        ticks: budget.ticks + 1,
        reductions_per_second: (reductions - budget.reductions) * 1_000_000 / window_us,
        reductions: reductions
    }
    |> tally(share)
    |> adjust()
  end

  @doc """
  Whether tier 2 sources should be sampled on tick number `tick`.

  Tier 2 is the only sampling with a per-tick cost worth skipping, and skipping
  it entirely would leave gauges frozen, so a shed level samples it less often
  rather than not at all.
  """
  @spec sample_tier_two?(t(), non_neg_integer()) :: boolean()
  def sample_tier_two?(%__MODULE__{level: 0}, _tick), do: true
  def sample_tier_two?(%__MODULE__{}, tick), do: rem(tick, 4) == 0

  @doc "The tick interval to use, given the current shed level."
  @spec interval(t(), pos_integer()) :: pos_integer()
  def interval(%__MODULE__{level: 2} = budget, configured) do
    min(configured * 4, budget.max_tick)
  end

  def interval(%__MODULE__{}, configured), do: configured

  @doc "The budget as it appears in `Kepler.status/0` and in event payloads."
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = budget) do
    %{
      share: Float.round(budget.share, 6),
      limit: budget.limit,
      level: budget.level,
      reductions_per_second: Float.round(budget.reductions_per_second, 1),
      schedulers: budget.schedulers
    }
  end

  defp tally(%__MODULE__{limit: :infinity} = budget, _share), do: budget

  defp tally(budget, share) when share > budget.limit do
    %{budget | over: budget.over + 1, under: 0}
  end

  defp tally(budget, _share), do: %{budget | over: 0, under: budget.under + 1}

  defp adjust(%__MODULE__{limit: :infinity} = budget), do: budget

  defp adjust(%__MODULE__{level: level} = budget) when level < 2 do
    if budget.over >= budget.shed_after do
      %{budget | level: level + 1, over: 0}
    else
      restore(budget)
    end
  end

  defp adjust(budget), do: restore(budget)

  defp restore(%__MODULE__{level: 0} = budget), do: budget

  defp restore(budget) do
    if budget.under >= budget.restore_after do
      %{budget | level: budget.level - 1, under: 0}
    else
      budget
    end
  end
end
