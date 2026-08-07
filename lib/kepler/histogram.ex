defmodule Kepler.Histogram do
  @moduledoc """
  A fixed-layout, allocation-free histogram backed by an `:counters` array.

  Percentiles are the one measurement you cannot compute from a plain counter,
  and computing them the obvious way — keeping the samples — costs an
  allocation on every event. Kepler instead keeps a bucketed distribution: a
  value is mapped to a bucket with a handful of integer operations, and
  recording it is a single atomic increment.

  ## Layout

  Buckets are log-linear, the same scheme HdrHistogram uses. Values below
  #{16} land in their own exact bucket; above that, each power of two is split
  into 16 sub-buckets. That bounds the relative error at 1/16 — under 6.25% —
  across the whole range, while needing only #{960} slots to cover every
  positive 64-bit integer.

  A bucket's reported value is its **upper** bound, so "p99 = 2431" reads as
  "99% of samples were at or below 2431" — never an undershoot, which is the
  semantic you want when the number is feeding a threshold.

  ## Reading

  Counters only ever increase, so a tick reads the whole array and subtracts
  the previous read. `delta/2` does that, and `percentile/3` interpolates over
  the result.

      iex> ref = :counters.new(Kepler.Histogram.slots(), [:write_concurrency])
      iex> Enum.each([100, 120, 5_000], &Kepler.Histogram.record(ref, &1))
      iex> {counts, total} = Kepler.Histogram.delta(Kepler.Histogram.snapshot(ref), Kepler.Histogram.zeros())
      iex> total
      3
      iex> Kepler.Histogram.percentile(counts, total, 50) in 120..128
      true
  """

  import Bitwise

  # 2^4 = 16 sub-buckets per power of two, bounding relative error at 6.25%.
  @sub_bits 4
  @sub_count 16
  @sub_mask 15

  # The highest index reachable by a positive 64-bit integer:
  # exponent 62 -> (62 - 4 + 1) * 16 + 15 + 1.
  @slots 960

  @zeros List.duplicate(0, @slots)

  @typedoc "Per-bucket counts, index 1 of the array first."
  @type counts :: [non_neg_integer()]

  @doc """
  Number of `:counters` slots a histogram needs.

  Allocate the array with `:counters.new(Kepler.Histogram.slots(), [:write_concurrency])`.
  """
  @spec slots() :: pos_integer()
  def slots, do: @slots

  @doc "A zeroed baseline, for the first `delta/2` after installation."
  @spec zeros() :: counts()
  def zeros, do: @zeros

  @doc """
  Records `value` into `ref`.

  Runs on the caller's process — which is the process that emitted the
  telemetry event — so it does exactly one atomic increment and nothing else.
  Non-numeric and negative values are ignored rather than raised, because a
  raising telemetry handler is detached by `:telemetry` and takes the host's
  emitting process down with it on the way.
  """
  @spec record(:counters.counters_ref(), term()) :: :ok
  def record(ref, value) when is_integer(value) and value >= 0 do
    :counters.add(ref, bucket_index(value), 1)
  end

  def record(ref, value) when is_float(value) and value >= 0.0 do
    :counters.add(ref, bucket_index(trunc(value)), 1)
  end

  def record(_ref, _value), do: :ok

  @doc """
  The 1-based `:counters` index that `value` belongs to.

  Exact for `0..15`; log-linear above that.
  """
  @spec bucket_index(non_neg_integer()) :: pos_integer()
  def bucket_index(value) when value < @sub_count, do: value + 1

  def bucket_index(value) do
    exp = exponent(value)
    sub = value >>> (exp - @sub_bits) &&& @sub_mask
    min((exp - @sub_bits + 1) * @sub_count + sub + 1, @slots)
  end

  @doc """
  The largest value that maps to `index`.

  This is what percentile queries report, so a reported value never undershoots
  the true sample.
  """
  @spec bucket_upper(pos_integer()) :: non_neg_integer()
  def bucket_upper(index) when index <= @sub_count, do: index - 1

  def bucket_upper(index) do
    zero_based = index - 1
    shift = div(zero_based, @sub_count) - 1
    lower = (@sub_count + rem(zero_based, @sub_count)) <<< shift
    lower + (1 <<< shift) - 1
  end

  @doc "Reads every bucket out of `ref`."
  @spec snapshot(:counters.counters_ref()) :: counts()
  def snapshot(ref) do
    for i <- 1..@slots, do: :counters.get(ref, i)
  end

  @doc """
  Per-bucket difference between two snapshots, plus the total sample count.

  Counters only grow, so this is what turns a monotonic array into "what
  happened during the last tick".
  """
  @spec delta(counts(), counts()) :: {counts(), non_neg_integer()}
  def delta(now, previous) do
    {diffs, total} =
      now
      |> Enum.zip(previous)
      |> Enum.map_reduce(0, fn {a, b}, acc -> {a - b, acc + a - b} end)

    {diffs, total}
  end

  @doc """
  The `p`th percentile of `counts`, or `nil` when `total` is zero.

  `p` is a number in `0..100`. The result is the upper bound of the bucket the
  percentile falls in.
  """
  @spec percentile(counts(), non_neg_integer(), number()) :: non_neg_integer() | nil
  def percentile(_counts, 0, _p), do: nil

  def percentile(counts, total, p) when total > 0 do
    target = max(1, ceil(p / 100 * total))
    walk(counts, 1, 0, target)
  end

  defp walk([], _index, _acc, _target), do: nil

  defp walk([count | rest], index, acc, target) do
    acc = acc + count

    if count > 0 and acc >= target do
      bucket_upper(index)
    else
      walk(rest, index + 1, acc, target)
    end
  end

  # floor(log2(value)) for positive integers. `:math.log2/1` is fast but loses
  # precision on large values and near powers of two, so the result is nudged
  # into place with two shifts rather than trusted outright.
  defp exponent(value) do
    guess = trunc(:math.log2(value))

    cond do
      1 <<< (guess + 1) <= value -> guess + 1
      1 <<< guess > value -> guess - 1
      true -> guess
    end
  end
end
