defmodule Kepler.RingBuffer do
  @moduledoc """
  A fixed-size ring of recent terms, written in O(1) and read only when a
  watch fires.

  An event that says "the queue passed 10,000" is a number going up. An event
  that also carries the last 25 things that went through the queue is
  actionable. That is what this is for.

  Writes take an atomic sequence number and overwrite one ETS slot — no
  scanning, no trimming, no growth. Reads happen once, at fire time, and are
  allowed to be comparatively expensive.

  Two writers racing for the same slot is not an error: the later write wins
  and the ring stays exactly `size` entries deep. Sequence numbers are stored
  alongside each entry so reads can order and discard stale slots.

      iex> ring = Kepler.RingBuffer.new(3)
      iex> Enum.each(1..5, &Kepler.RingBuffer.push(ring, &1))
      iex> Kepler.RingBuffer.to_list(ring)
      [3, 4, 5]
  """

  @enforce_keys [:table, :index, :size]
  defstruct [:table, :index, :size]

  @typedoc "A ring buffer handle. Safe to copy into other processes."
  @type t :: %__MODULE__{
          table: :ets.table(),
          index: :atomics.atomics_ref(),
          size: pos_integer()
        }

  @doc """
  Allocates a ring holding the last `size` terms.

  The backing ETS table is owned by the calling process and dies with it, so
  create rings from a process that lives as long as the watches that use them.
  """
  @spec new(pos_integer()) :: t()
  def new(size) when is_integer(size) and size > 0 do
    table =
      :ets.new(:kepler_ring, [
        :set,
        :public,
        write_concurrency: true,
        read_concurrency: true
      ])

    %__MODULE__{table: table, index: :atomics.new(1, signed: false), size: size}
  end

  @doc "The ring's capacity. Constant for the ring's lifetime."
  @spec size(t()) :: pos_integer()
  def size(%__MODULE__{size: size}), do: size

  @doc """
  Appends `term`, overwriting the oldest entry once the ring is full.

  This is the only part of a ring buffer that runs on a hot path, so it is one
  atomic add and one ETS insert. Opting a watch into context capture moves it
  up a cost tier — see `Kepler`.
  """
  @spec push(t(), term()) :: :ok
  def push(%__MODULE__{table: table, index: index, size: size}, term) do
    seq = :atomics.add_get(index, 1, 1)
    :ets.insert(table, {rem(seq, size), seq, term})
    :ok
  end

  @doc "Every entry currently held, oldest first."
  @spec to_list(t()) :: [term()]
  def to_list(%__MODULE__{} = ring), do: take(ring, ring.size)

  @doc "The `count` most recent entries, oldest first."
  @spec take(t(), non_neg_integer()) :: [term()]
  def take(%__MODULE__{}, 0), do: []

  def take(%__MODULE__{table: table}, count) when count > 0 do
    table
    |> :ets.tab2list()
    |> Enum.sort_by(fn {_slot, seq, _term} -> seq end)
    |> Enum.take(-count)
    |> Enum.map(fn {_slot, _seq, term} -> term end)
  end

  @doc "Releases the backing table. Safe to call more than once."
  @spec destroy(t()) :: :ok
  def destroy(%__MODULE__{table: table}) do
    :ets.delete(table)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
