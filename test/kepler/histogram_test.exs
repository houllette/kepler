defmodule Kepler.HistogramTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Kepler.Histogram

  doctest Kepler.Histogram

  describe "bucket_index/1" do
    test "is exact for values below the sub-bucket count" do
      # The first 16 values each get their own bucket, so no precision is lost
      # in the range where a latency threshold is most likely to be an integer.
      for v <- 0..15 do
        assert Histogram.bucket_upper(Histogram.bucket_index(v)) == v
      end
    end

    test "is monotonically non-decreasing" do
      values = [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 1_000, 1_000_000, 1 <<< 40]

      indexes = Enum.map(values, &Histogram.bucket_index/1)

      assert indexes == Enum.sort(indexes)
    end

    test "starts at 1 so it can index a :counters array directly" do
      assert Histogram.bucket_index(0) == 1
    end

    test "never exceeds the allocated slot count, even for bignums" do
      assert Histogram.bucket_index(1 <<< 62) <= Histogram.slots()
      assert Histogram.bucket_index(1 <<< 200) == Histogram.slots()
    end

    test "keeps relative error under 7% across the full range" do
      # 16 sub-buckets per power of two bounds the error at 1/16 = 6.25%.
      for exp <- 4..48, offset <- [0, 1, 7, 100] do
        v = (1 <<< exp) + offset
        upper = Histogram.bucket_upper(Histogram.bucket_index(v))

        assert upper >= v, "bucket upper bound #{upper} must not undershoot #{v}"
        assert (upper - v) / v < 0.07, "error for #{v} exceeded 7%"
      end
    end
  end

  describe "bucket_upper/1" do
    test "round-trips: a value always lands in a bucket that contains it" do
      for v <- [0, 5, 16, 33, 100, 5_000, 1_000_000, 999_999_999] do
        i = Histogram.bucket_index(v)
        upper = Histogram.bucket_upper(i)
        lower = if i == 1, do: 0, else: Histogram.bucket_upper(i - 1) + 1

        assert v >= lower and v <= upper,
               "#{v} landed in bucket #{i} with bounds #{lower}..#{upper}"
      end
    end
  end

  describe "record/2 and snapshot/1" do
    test "records values into their buckets" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      Histogram.record(ref, 5)
      Histogram.record(ref, 5)
      Histogram.record(ref, 100)

      counts = Histogram.snapshot(ref)

      assert Enum.at(counts, Histogram.bucket_index(5) - 1) == 2
      assert Enum.at(counts, Histogram.bucket_index(100) - 1) == 1
      assert Enum.sum(counts) == 3
    end

    test "ignores negative values rather than crashing the emitting process" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      assert Histogram.record(ref, -1) == :ok
      assert Enum.sum(Histogram.snapshot(ref)) == 0
    end

    test "truncates floats" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      Histogram.record(ref, 5.9)

      assert Enum.at(Histogram.snapshot(ref), Histogram.bucket_index(5) - 1) == 1
    end
  end

  describe "delta/2" do
    test "returns per-bucket differences and the total" do
      before = [0, 3, 0, 1]
      now = [0, 5, 2, 1]

      assert Histogram.delta(now, before) == {[0, 2, 2, 0], 4}
    end

    test "returns a zero total when nothing was recorded" do
      assert Histogram.delta([1, 2, 3], [1, 2, 3]) == {[0, 0, 0], 0}
    end
  end

  describe "percentile/3" do
    test "returns nil when there is no data" do
      assert Histogram.percentile([0, 0, 0], 0, 99) == nil
    end

    test "recovers a known distribution within the bucket error bound" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      for v <- 1..1000, do: Histogram.record(ref, v)

      {counts, total} = Histogram.delta(Histogram.snapshot(ref), Histogram.zeros())
      assert total == 1000

      p50 = Histogram.percentile(counts, total, 50)
      p99 = Histogram.percentile(counts, total, 99)

      assert_in_delta p50, 500, 500 * 0.07
      assert_in_delta p99, 990, 990 * 0.07
      assert p99 > p50
    end

    test "p100 reports the largest observed bucket" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      Histogram.record(ref, 10)
      Histogram.record(ref, 10_000)

      {counts, total} = Histogram.delta(Histogram.snapshot(ref), Histogram.zeros())

      assert Histogram.percentile(counts, total, 100) >= 10_000
    end

    test "p0 reports the smallest observed bucket" do
      ref = :counters.new(Histogram.slots(), [:write_concurrency])

      Histogram.record(ref, 7)
      Histogram.record(ref, 9_000)

      {counts, total} = Histogram.delta(Histogram.snapshot(ref), Histogram.zeros())

      assert Histogram.percentile(counts, total, 0) == 7
    end
  end
end
