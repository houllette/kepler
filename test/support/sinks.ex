defmodule Kepler.RaisingSink do
  @moduledoc false
  # `Kepler.Sink.Callback` rescues its handler, so a sink that genuinely raises
  # out of `deliver/2` needs to be its own module.

  @behaviour Kepler.Sink

  @impl Kepler.Sink
  def init(opts), do: {:ok, Keyword.get(opts, :reason, "sink exploded")}

  @impl Kepler.Sink
  def deliver(_event, reason), do: raise(reason)
end

defmodule Kepler.WedgedSink do
  @moduledoc false
  # Accepts the event and then never returns, the way an endpoint that opens a
  # connection and stops talking does.

  @behaviour Kepler.Sink

  @impl Kepler.Sink
  def init(opts), do: {:ok, Keyword.get(opts, :notify)}

  @impl Kepler.Sink
  def deliver(event, notify) do
    if notify, do: send(notify, {:wedged, event})
    Process.sleep(:infinity)
  end
end
