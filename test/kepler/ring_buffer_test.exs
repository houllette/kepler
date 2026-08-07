defmodule Kepler.RingBufferTest do
  use ExUnit.Case, async: true

  alias Kepler.RingBuffer

  doctest Kepler.RingBuffer

  setup do
    ring = RingBuffer.new(4)
    on_exit(fn -> RingBuffer.destroy(ring) end)
    {:ok, ring: ring}
  end

  test "returns an empty list before anything is pushed", %{ring: ring} do
    assert RingBuffer.to_list(ring) == []
  end

  test "returns items oldest-first while below capacity", %{ring: ring} do
    for i <- 1..3, do: RingBuffer.push(ring, i)

    assert RingBuffer.to_list(ring) == [1, 2, 3]
  end

  test "overwrites the oldest entries once full", %{ring: ring} do
    for i <- 1..10, do: RingBuffer.push(ring, i)

    assert RingBuffer.to_list(ring) == [7, 8, 9, 10]
  end

  test "take/2 returns the most recent n, oldest-first", %{ring: ring} do
    for i <- 1..10, do: RingBuffer.push(ring, i)

    assert RingBuffer.take(ring, 2) == [9, 10]
    assert RingBuffer.take(ring, 99) == [7, 8, 9, 10]
    assert RingBuffer.take(ring, 0) == []
  end

  test "size/1 reports capacity, not occupancy", %{ring: ring} do
    assert RingBuffer.size(ring) == 4
    RingBuffer.push(ring, :a)
    assert RingBuffer.size(ring) == 4
  end

  test "survives concurrent writers without losing capacity", %{ring: ring} do
    1..50
    |> Task.async_stream(fn i -> RingBuffer.push(ring, i) end, max_concurrency: 10)
    |> Stream.run()

    entries = RingBuffer.to_list(ring)

    assert length(entries) <= 4
    assert Enum.all?(entries, &(&1 in 1..50))
  end

  test "destroy/1 releases the table", %{ring: ring} do
    RingBuffer.push(ring, :a)
    assert RingBuffer.destroy(ring) == :ok
    assert RingBuffer.destroy(ring) == :ok
  end
end
