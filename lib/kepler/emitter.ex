defmodule Kepler.Emitter do
  @moduledoc """
  The bounded queue between a firing watch and the outside world.

  Firing must never block evaluation, and a wedged endpoint must never become a
  memory leak. So the poller casts an event here and moves on; this process
  holds a fixed-size queue and runs a bounded number of deliveries at a time,
  under `Kepler`'s own task supervisor.

  When the queue is full, events are dropped and counted. That is the whole
  policy. There is no retry and no durable spool: a delivery lost to a crash is
  gone, and `Kepler.status/0` will tell you how many. Anything else means
  either unbounded growth or retrying into a cluster that is already having a
  bad day.

  ## Fan-out

  An event routed to several sinks is delivered to all of them **concurrently**,
  and each delivery is isolated from the others. A sink that raises, exits, or
  wedges cannot stop its siblings receiving the same event — it is recorded as
  that sink's failure and the rest carry on.

  Two bounds apply, and they compose:

    * `:max_in_flight` caps how many *events* are being delivered at once.
    * A wedged sink is killed after `:delivery_timeout`, so it cannot hold an
      in-flight slot forever behind an endpoint that accepted the connection and
      then stopped talking.

  So the ceiling on concurrent outbound requests is `max_in_flight` times the
  number of sinks a watch routes to — a small, static number, since sinks are
  configured rather than discovered.

  ## Telemetry

  Kepler emits its own events, so you can watch the watcher:

    * `[:kepler, :delivery, :stop]` — `%{duration: native}`, with `:watch`,
      `:sink`, `:module`, and `:result` in metadata.
    * `[:kepler, :delivery, :exception]` — a sink that raised, exited, or timed
      out. `%{count: 1}`, with `:watch`, `:sink`, and `:reason`.
    * `[:kepler, :event, :dropped]` — `%{count: 1}`, with `:watch`,
      `:severity`, and `:reason` (`:queue_full`).
  """

  use GenServer

  require Logger

  alias Kepler.Event
  alias Kepler.RingBuffer
  alias Kepler.Sink

  @recent_size 50

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Queues `event` for delivery.

  A cast, so it never blocks the caller — the poller is the only producer and
  it produces at most one event per watch per tick, which is why an unbounded
  mailbox is not a risk here. The bound that matters is the delivery queue,
  which this process enforces.
  """
  @spec emit(Event.t(), :all | [atom()]) :: :ok
  def emit(%Event{} = event, sinks \\ :all) do
    GenServer.cast(__MODULE__, {:emit, event, sinks})
  end

  @doc false
  @spec recent(pos_integer()) :: [Event.t()]
  def recent(count \\ 25), do: GenServer.call(__MODULE__, {:recent, count})

  @doc false
  @spec stats() :: map()
  def stats, do: GenServer.call(__MODULE__, :stats)

  @doc false
  @spec drain(timeout()) :: :ok | {:error, :timeout}
  def drain(timeout \\ 5_000) do
    GenServer.call(__MODULE__, :drain, timeout)
  catch
    :exit, {:timeout, _call} -> {:error, :timeout}
  end

  @impl GenServer
  def init(opts) do
    buffer = Keyword.fetch!(opts, :buffer)

    case Sink.build(Keyword.fetch!(opts, :sinks)) do
      {:ok, sinks} ->
        {:ok,
         %{
           sinks: sinks,
           queue: :queue.new(),
           size: 0,
           max_size: buffer.max_size,
           max_in_flight: buffer.max_in_flight,
           delivery_timeout: buffer.delivery_timeout,
           drop: buffer.drop,
           in_flight: %{},
           dropped: 0,
           delivered: 0,
           failed: 0,
           waiters: [],
           ring: RingBuffer.new(@recent_size)
         }}

      {:error, message} ->
        {:stop, {:sink_error, message}}
    end
  end

  @impl GenServer
  def handle_cast({:emit, event, sinks}, state) do
    RingBuffer.push(state.ring, event)

    {:noreply, state |> enqueue({event, sinks}) |> dispatch()}
  end

  @impl GenServer
  def handle_call({:recent, count}, _from, state) do
    {:reply, RingBuffer.take(state.ring, count), state}
  end

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       queued: state.size,
       in_flight: map_size(state.in_flight),
       dropped: state.dropped,
       delivered: state.delivered,
       failed: state.failed,
       sinks: Enum.map(state.sinks, & &1.name)
     }, state}
  end

  def handle_call(:drain, from, state) do
    if idle?(state) do
      {:reply, :ok, state}
    else
      {:noreply, %{state | waiters: [from | state.waiters]}}
    end
  end

  @impl GenServer
  def handle_info({ref, _result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, state |> complete(ref, :ok) |> dispatch() |> notify()}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    {:noreply, state |> complete(ref, {:down, reason}) |> dispatch() |> notify()}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    RingBuffer.destroy(state.ring)
    :ok
  end

  # -- queue -------------------------------------------------------------

  # Dropping the oldest keeps the freshest picture of what is wrong, which is
  # what an on-call human wants. Dropping the newest — refusing what just
  # arrived — keeps the first sign of trouble, which is what a post-mortem
  # wants. Both are defensible; the default is :oldest.
  defp enqueue(%{size: size, max_size: max, drop: :newest} = state, entry) when size >= max do
    count_drop(entry)
    %{state | dropped: state.dropped + 1}
  end

  defp enqueue(%{size: size, max_size: max} = state, entry) when size >= max do
    {{:value, dropped}, queue} = :queue.out(state.queue)
    count_drop(dropped)

    enqueue(%{state | queue: queue, size: size - 1, dropped: state.dropped + 1}, entry)
  end

  defp enqueue(state, entry) do
    %{state | queue: :queue.in(entry, state.queue), size: state.size + 1}
  end

  defp count_drop({event, _sinks}) do
    :telemetry.execute([:kepler, :event, :dropped], %{count: 1}, %{
      watch: event.watch,
      severity: event.severity,
      reason: :queue_full
    })
  end

  defp dispatch(%{sinks: []} = state) do
    # Nowhere to send: drain the queue rather than let it back up behind a
    # configuration mistake that has already been warned about at boot.
    %{state | queue: :queue.new(), size: 0}
  end

  defp dispatch(state) do
    if map_size(state.in_flight) >= state.max_in_flight or state.size == 0 do
      state
    else
      {{:value, {event, names} = entry}, queue} = :queue.out(state.queue)
      targets = Sink.route(state.sinks, names)

      timeout = state.delivery_timeout

      task =
        Task.Supervisor.async_nolink(Kepler.TaskSupervisor, fn ->
          deliver_all(event, targets, timeout)
        end)

      dispatch(%{
        state
        | queue: queue,
          size: state.size - 1,
          in_flight: Map.put(state.in_flight, task.ref, entry)
      })
    end
  end

  defp complete(state, ref, outcome) do
    case Map.pop(state.in_flight, ref) do
      {nil, _in_flight} -> state
      {{event, _sinks}, in_flight} -> tally(%{state | in_flight: in_flight}, event, outcome)
    end
  end

  defp tally(state, _event, :ok), do: %{state | delivered: state.delivered + 1}

  defp tally(state, event, {:down, reason}) do
    Logger.error("[kepler] delivery of #{event.watch} crashed: #{inspect(reason)}")
    %{state | failed: state.failed + 1}
  end

  defp notify(state) do
    if idle?(state) do
      Enum.each(state.waiters, &GenServer.reply(&1, :ok))
      %{state | waiters: []}
    else
      state
    end
  end

  defp idle?(state), do: state.size == 0 and map_size(state.in_flight) == 0

  # -- delivery ----------------------------------------------------------

  # One task per sink, so the sinks for an event run concurrently and a sink
  # that raises, exits, or wedges is contained to its own element rather than
  # taking the delivery — and its siblings — down with it.
  defp deliver_all(event, sinks, timeout) do
    Kepler.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(sinks, &deliver_one(event, &1),
      max_concurrency: max(length(sinks), 1),
      timeout: timeout,
      on_timeout: :kill_task
    )
    |> Enum.zip(sinks)
    |> Enum.each(fn {outcome, sink} -> settle(outcome, event, sink) end)
  end

  defp deliver_one(event, sink) do
    start = System.monotonic_time()
    result = sink.module.deliver(payload(event, sink), sink.state)

    :telemetry.execute(
      [:kepler, :delivery, :stop],
      %{duration: System.monotonic_time() - start},
      %{watch: event.watch, sink: sink.name, module: sink.module, result: result}
    )

    log_failure(result, event, sink)
    result
  end

  defp settle({:ok, _result}, _event, _sink), do: :ok

  defp settle({:exit, reason}, event, sink) do
    :telemetry.execute(
      [:kepler, :delivery, :exception],
      %{count: 1},
      %{watch: event.watch, sink: sink.name, module: sink.module, reason: reason}
    )

    Logger.error(
      "[kepler] sink #{inspect(sink.name)} #{describe_exit(reason)} delivering " <>
        "#{event.watch}; other sinks for this event were unaffected"
    )
  end

  defp describe_exit(:timeout), do: "timed out"
  defp describe_exit(reason), do: "crashed (#{inspect(reason)})"

  defp payload(event, %{formats?: true} = sink), do: sink.module.format(event)
  defp payload(event, _sink), do: event

  defp log_failure(:ok, _event, _sink), do: :ok

  defp log_failure({:error, reason}, event, sink) do
    Logger.warning(
      "[kepler] sink #{inspect(sink.name)} could not deliver #{event.watch}: #{inspect(reason)}"
    )
  end

  defp log_failure(other, event, sink) do
    Logger.warning(
      "[kepler] sink #{inspect(sink.name)} returned #{inspect(other)} delivering " <>
        "#{event.watch}; a sink must return :ok or {:error, reason}"
    )
  end
end
