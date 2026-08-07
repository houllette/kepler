defmodule Kepler.Application do
  @moduledoc false
  # Kepler is a library, but it needs long-running processes to watch condition
  # state and deliver webhooks, so it starts its own supervision tree when the
  # host application boots. Adding the dependency is all it takes.

  use Application

  @impl Application
  def start(_type, _args) do
    Kepler.Supervisor.start_link()
  end
end
