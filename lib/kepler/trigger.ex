defmodule Kepler.Trigger do
  @moduledoc """
  The debounce state machine behind every watch.

  Every reactive system dies of alert storms, so `sustained:` and `cooldown:`
  are part of the declaration rather than something a consumer bolts on later.
  This module is where they are enforced, and it is deliberately pure: it takes
  the current state, whether the condition was met, and the clock, and returns
  what to do.

  ## States

    * `:idle` — the condition is not met.
    * `:pending` — the condition is met but has not held for `sustained:` yet.
    * `:firing` — the condition has been met long enough. A notice may or may
      not have gone out, depending on `cooldown:`.

  `:firing` and "a notice was sent" are deliberately separate. Inside a
  cooldown window the watch is still firing; it just stops saying so.

  ## What `cooldown:` means

  A watch is *edge-triggered by default*: with `cooldown: 0` it notifies once
  when the condition becomes true and then stays quiet for as long as it holds,
  however many ticks that is. Setting `cooldown: :timer.minutes(5)` opts into
  *repeating* — a reminder at most every five minutes while the condition is
  still true.

  The same window also gates a fresh episode, so a condition that flaps on and
  off cannot notify more than once per cooldown either way.
  """

  @enforce_keys [:state]
  defstruct state: :idle, since: nil, last_fired_at: nil

  @typedoc "The lifecycle state of a single watch."
  @type state :: :idle | :pending | :firing

  @type t :: %__MODULE__{
          state: state(),
          since: integer() | nil,
          last_fired_at: integer() | nil
        }

  @typedoc """
  Debounce settings, taken straight from the watch declaration.

    * `:sustained` — how long, in milliseconds, the condition must hold before
      the watch fires.
    * `:cooldown` — the minimum gap, in milliseconds, between notices. Zero
      means "notify once per episode and do not repeat".
    * `:notify_resolved` — whether clearing a firing watch emits a notice.
  """
  @type opts :: [
          sustained: non_neg_integer(),
          cooldown: non_neg_integer(),
          notify_resolved: boolean()
        ]

  @typedoc "What the caller should do about this transition."
  @type action :: :none | :fire | :resolve

  @doc "A fresh trigger, idle and never fired."
  @spec new() :: t()
  def new, do: %__MODULE__{state: :idle}

  @doc "Whether the watch is currently considered to be firing."
  @spec firing?(t()) :: boolean()
  def firing?(%__MODULE__{state: :firing}), do: true
  def firing?(%__MODULE__{}), do: false

  @doc """
  Advances the machine one tick.

  `met?` is the result of evaluating the watch's condition, `now` is a
  monotonic millisecond timestamp, and `opts` are the watch's debounce
  settings. Returns the action to take and the next state.

  Callers must skip this entirely when a watch has no data for the tick —
  holding state is the correct response to "no opinion", and feeding in a
  spurious `false` would silently reset a sustained window.
  """
  @spec step(t(), boolean(), integer(), opts()) :: {action(), t()}
  def step(trigger, met?, now, opts)

  def step(%__MODULE__{} = trigger, false, _now, opts) do
    clear(trigger, Keyword.fetch!(opts, :notify_resolved))
  end

  def step(%__MODULE__{state: :idle} = trigger, true, now, opts) do
    enter(trigger, now, opts)
  end

  def step(%__MODULE__{state: :pending} = trigger, true, now, opts) do
    if now - trigger.since >= Keyword.fetch!(opts, :sustained) do
      attempt_fire(trigger, now, :new_episode, opts)
    else
      {:none, trigger}
    end
  end

  def step(%__MODULE__{state: :firing} = trigger, true, now, opts) do
    attempt_fire(trigger, now, :continuing, opts)
  end

  # A watch that has never been met starts its sustained window now; one with
  # no window at all goes straight to a fire attempt.
  defp enter(trigger, now, opts) do
    case Keyword.fetch!(opts, :sustained) do
      0 -> attempt_fire(trigger, now, :new_episode, opts)
      _ -> {:none, %{trigger | state: :pending, since: now}}
    end
  end

  # Only a watch that actually sent a notice can resolve. A pending watch that
  # clears never told anyone anything, so there is nothing to take back.
  defp clear(%__MODULE__{state: :firing} = trigger, true) do
    {:resolve, %{trigger | state: :idle, since: nil}}
  end

  defp clear(%__MODULE__{} = trigger, _notify_resolved) do
    {:none, %{trigger | state: :idle, since: nil}}
  end

  # The watch is firing either way. Whether that becomes a notice is the
  # cooldown's call.
  defp attempt_fire(trigger, now, episode, opts) do
    firing = %{trigger | state: :firing, since: trigger.since || now}

    if suppressed?(trigger.last_fired_at, now, Keyword.fetch!(opts, :cooldown), episode) do
      {:none, firing}
    else
      {:fire, %{firing | last_fired_at: now}}
    end
  end

  # Nothing has ever been sent, so nothing can be suppressed.
  defp suppressed?(nil, _now, _cooldown, _episode), do: false

  # A watch that is already firing only repeats if it was asked to.
  defp suppressed?(_last_fired_at, _now, 0, :continuing), do: true

  defp suppressed?(last_fired_at, now, cooldown, _episode), do: now - last_fired_at < cooldown
end
