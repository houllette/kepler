defmodule Kepler.TriggerTest do
  use ExUnit.Case, async: true

  alias Kepler.Trigger

  defp opts(overrides \\ []) do
    Keyword.merge([sustained: 0, cooldown: 0, notify_resolved: false], overrides)
  end

  describe "immediate firing" do
    test "fires on the first tick the condition is met" do
      assert {:fire, t} = Trigger.step(Trigger.new(), true, 0, opts())
      assert t.state == :firing
    end

    test "does not fire while the condition is unmet" do
      assert {:none, t} = Trigger.step(Trigger.new(), false, 0, opts())
      assert t.state == :idle
    end

    test "does not re-fire on every subsequent tick" do
      {:fire, t} = Trigger.step(Trigger.new(), true, 0, opts())

      assert {:none, t} = Trigger.step(t, true, 1_000, opts())
      assert {:none, _t} = Trigger.step(t, true, 2_000, opts())
    end
  end

  describe "sustained" do
    test "waits for the condition to hold for the full window" do
      o = opts(sustained: 30_000)

      assert {:none, t} = Trigger.step(Trigger.new(), true, 0, o)
      assert t.state == :pending
      assert {:none, t} = Trigger.step(t, true, 29_999, o)
      assert {:fire, t} = Trigger.step(t, true, 30_000, o)
      assert t.state == :firing
    end

    test "a single unmet tick resets the window" do
      o = opts(sustained: 30_000)

      {:none, t} = Trigger.step(Trigger.new(), true, 0, o)
      {:none, t} = Trigger.step(t, false, 10_000, o)
      assert t.state == :idle

      {:none, t} = Trigger.step(t, true, 20_000, o)
      assert {:none, t} = Trigger.step(t, true, 49_000, o)
      assert {:fire, _t} = Trigger.step(t, true, 50_000, o)
    end
  end

  describe "cooldown" do
    test "suppresses a re-fire inside the window but keeps the firing state" do
      o = opts(cooldown: 60_000, notify_resolved: false)

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, o)
      {:none, t} = Trigger.step(t, false, 1_000, o)
      assert t.state == :idle

      assert {:none, t} = Trigger.step(t, true, 2_000, o)
      assert t.state == :firing
    end

    test "allows a re-fire once the window has elapsed" do
      o = opts(cooldown: 60_000)

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, o)
      {:none, t} = Trigger.step(t, false, 1_000, o)

      assert {:fire, _t} = Trigger.step(t, true, 60_000, o)
    end

    test "suppresses a sustained re-fire too" do
      o = opts(sustained: 5_000, cooldown: 60_000)

      {:none, t} = Trigger.step(Trigger.new(), true, 0, o)
      {:fire, t} = Trigger.step(t, true, 5_000, o)
      {:none, t} = Trigger.step(t, false, 6_000, o)
      {:none, t} = Trigger.step(t, true, 7_000, o)

      assert {:none, _t} = Trigger.step(t, true, 12_000, o)
    end

    test "keeps firing while continuously met, re-notifying once per cooldown" do
      o = opts(cooldown: 10_000)

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, o)
      {:none, t} = Trigger.step(t, true, 5_000, o)

      assert {:fire, _t} = Trigger.step(t, true, 10_000, o)
    end
  end

  describe "resolution" do
    test "emits a resolve when the condition clears, if asked" do
      o = opts(notify_resolved: true)

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, o)

      assert {:resolve, t} = Trigger.step(t, false, 1_000, o)
      assert t.state == :idle
    end

    test "does not emit a resolve for a watch that never fired" do
      o = opts(sustained: 5_000, notify_resolved: true)

      {:none, t} = Trigger.step(Trigger.new(), true, 0, o)
      assert {:none, _t} = Trigger.step(t, false, 1_000, o)
    end

    test "stays silent when resolution notices are off" do
      o = opts(notify_resolved: false)

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, o)
      assert {:none, _t} = Trigger.step(t, false, 1_000, o)
    end
  end

  describe "firing?/1" do
    test "reflects the current state" do
      refute Trigger.firing?(Trigger.new())

      {:fire, t} = Trigger.step(Trigger.new(), true, 0, opts())
      assert Trigger.firing?(t)

      {:none, t} = Trigger.step(t, false, 1, opts())
      refute Trigger.firing?(t)
    end
  end
end
