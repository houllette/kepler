defmodule Kepler.FakeTransport do
  @moduledoc false
  # Records webhook requests and replies with whatever the test queued, so the
  # sink can be exercised without a socket.

  @behaviour Kepler.Transport

  @doc "Queues the next response and registers the calling process as the recorder."
  def expect(pid, response), do: Process.put({__MODULE__, :expectation}, {pid, response})

  @impl Kepler.Transport
  def post(url, headers, body, _opts) do
    case Process.get({__MODULE__, :expectation}) do
      {pid, response} ->
        send(pid, {:posted, url, headers, body})
        response

      nil ->
        {:error, :no_expectation}
    end
  end
end
