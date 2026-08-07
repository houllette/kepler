defmodule Kepler.BudgetTest do
  use ExUnit.Case, async: true

  alias Kepler.Budget

  defp budget(overrides \\ %{}) do
    Budget.new(
      Enum.into(overrides, %{share: 0.01, shed_after: 3, restore_after: 10, max_tick: 30_000})
    )
  end

  # One tick's worth of a given share, expressed as a duration over a 1s window.
  defp tick(budget, share) do
    window_us = 1_000_000
    Budget.observe(budget, round(share * window_us * budget.schedulers), window_us, 0)
  end

  defp tick_times(budget, share, count) do
    Enum.reduce(1..count, budget, fn _i, acc -> tick(acc, share) end)
  end

  describe "measuring" do
    test "reports the fraction of node compute the pass consumed" do
      observed = tick(budget(), 0.005)

      assert_in_delta observed.share, 0.005, 0.0001
    end

    test "reports Kepler's reduction rate over the window" do
      observed =
        budget()
        |> Budget.observe(100, 1_000_000, 5_000)
        |> Budget.observe(100, 1_000_000, 15_000)

      assert_in_delta observed.reductions_per_second, 10_000, 1
    end
  end

  describe "shedding" do
    test "stays at level 0 while under budget" do
      assert tick_times(budget(), 0.001, 20).level == 0
    end

    test "does not shed on a single slow tick" do
      budget = budget() |> tick(0.001) |> tick(0.5)

      assert budget.level == 0
    end

    test "sheds after the configured run of over-budget ticks" do
      budget = tick_times(budget(), 0.5, 3)

      assert budget.level == 1
    end

    test "sheds further if it stays over" do
      budget = tick_times(budget(), 0.5, 6)

      assert budget.level == 2
    end

    test "never sheds past level 2" do
      assert tick_times(budget(), 0.5, 60).level == 2
    end

    test "a single cheap tick resets the run toward shedding" do
      budget = budget() |> tick_times(0.5, 2) |> tick(0.0001) |> tick(0.5)

      assert budget.level == 0
    end
  end

  describe "restoring" do
    test "waits for a sustained run under budget before restoring" do
      shed = tick_times(budget(), 0.5, 3)
      assert shed.level == 1

      assert tick_times(shed, 0.0001, 9).level == 1
      assert tick_times(shed, 0.0001, 10).level == 0
    end
  end

  describe "effects" do
    test "level 0 samples tier 2 on every tick" do
      full = budget()

      assert Enum.all?(0..9, &Budget.sample_tier_two?(full, &1))
    end

    test "a shed level samples tier 2 on one tick in four" do
      shed = tick_times(budget(), 0.5, 3)

      assert Enum.count(0..11, &Budget.sample_tier_two?(shed, &1)) == 3
    end

    test "level 2 slows the tick, up to the configured maximum" do
      assert Budget.interval(budget(), 1_000) == 1_000
      assert Budget.interval(tick_times(budget(), 0.5, 3), 1_000) == 1_000
      assert Budget.interval(tick_times(budget(), 0.5, 6), 1_000) == 4_000
      assert Budget.interval(tick_times(budget(max_tick: 2_000), 0.5, 6), 1_000) == 2_000
    end
  end

  describe "share: :infinity" do
    test "never sheds, however expensive the pass is" do
      budget = tick_times(budget(share: :infinity), 5.0, 50)

      assert budget.level == 0
      assert Budget.interval(budget, 1_000) == 1_000
    end
  end

  describe "to_map/1" do
    test "is the shape reported in status and in every event payload" do
      reported = budget() |> tick(0.002) |> Budget.to_map()

      assert %{share: _s, limit: 0.01, level: 0, reductions_per_second: _r, schedulers: _n} =
               reported
    end
  end
end
