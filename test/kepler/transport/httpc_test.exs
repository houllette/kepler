defmodule Kepler.Transport.HttpcTest do
  @moduledoc false
  # The default transport marshals Elixir strings into the charlists :httpc
  # wants and builds its own TLS options. That is exactly the kind of code that
  # compiles fine and fails in production, so it is exercised against a real
  # socket rather than mocked.

  use ExUnit.Case, async: false

  alias Kepler.Event
  alias Kepler.Sink
  alias Kepler.Transport.Httpc
  alias Kepler.Watch

  setup_all do
    assert Httpc.ensure_started() == :ok
    :ok
  end

  defp event do
    Event.new(
      Watch.new(
        name: :checkout_latency,
        source: {:telemetry, [:my_app, :checkout, :stop]},
        tier: 1,
        measure: %{key: :duration, aggregate: {:percentile, 99}}
      ),
      :firing,
      %{value: 2_431, prev: 1_980, delta: 451, rate: 451.0, window_ms: 1_000}
    )
  end

  # A one-shot HTTP server. Returns the port it is listening on and forwards
  # the raw request to the test process.
  defp start_server!(status) do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, packet: :raw])

    {:ok, port} = :inet.port(listen)
    test = self()

    spawn_link(fn ->
      {:ok, socket} = :gen_tcp.accept(listen, 5_000)
      send(test, {:request, read_request(socket, "")})

      :gen_tcp.send(
        socket,
        "HTTP/1.1 #{status} Whatever\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
      )

      :gen_tcp.close(socket)
      :gen_tcp.close(listen)
    end)

    port
  end

  defp read_request(socket, acc) do
    if complete?(acc) do
      acc
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, data} -> read_request(socket, acc <> data)
        {:error, _reason} -> acc
      end
    end
  end

  defp complete?(request) do
    case String.split(request, "\r\n\r\n", parts: 2) do
      [headers, body] -> byte_size(body) >= content_length(headers)
      _incomplete -> false
    end
  end

  defp content_length(headers) do
    case Regex.run(~r/content-length:\s*(\d+)/i, headers) do
      [_match, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  describe "post/4" do
    test "sends a real request a real server can read" do
      port = start_server!(200)

      assert {:ok, 200} =
               Httpc.post(
                 "http://127.0.0.1:#{port}/hook",
                 [{"content-type", "application/json"}, {"kepler-watch", "checkout_latency"}],
                 ~s({"watch":"checkout_latency"}),
                 timeout: 2_000
               )

      assert_receive {:request, request}, 5_000
      assert request =~ "POST /hook HTTP/1.1"
      assert request =~ "kepler-watch: checkout_latency"
      assert request =~ "content-type: application/json"
      assert request =~ ~s({"watch":"checkout_latency"})
    end

    test "reports the response status rather than interpreting it" do
      port = start_server!(503)

      assert {:ok, 503} = Httpc.post("http://127.0.0.1:#{port}/x", [], "{}", timeout: 2_000)
      assert_receive {:request, _request}, 5_000
    end

    test "returns an error instead of raising when nothing is listening" do
      # Port 1 is privileged and never bound, so this refuses immediately.
      assert {:error, _reason} =
               Httpc.post("http://127.0.0.1:1/x", [], "{}", timeout: 1_000, connect_timeout: 500)
    end

    test "builds TLS options without blowing up on an https url" do
      assert {:error, _reason} =
               Httpc.post("https://127.0.0.1:1/x", [], "{}", timeout: 1_000, connect_timeout: 500)
    end
  end

  describe "through the webhook sink" do
    test "delivers a signed event over the wire" do
      port = start_server!(200)

      {:ok, state} =
        Sink.Webhook.init(url: "http://127.0.0.1:#{port}/hook", secret: "shhh")

      assert event() |> Sink.Webhook.format() |> Sink.Webhook.deliver(state) == :ok

      assert_receive {:request, request}, 5_000
      assert request =~ "kepler-signature: t="
      assert request =~ "kepler-watch: checkout_latency"

      [_headers, body] = String.split(request, "\r\n\r\n", parts: 2)
      assert JSON.decode!(body)["watch"] == "checkout_latency"
    end

    test "treats a server error as a failed delivery" do
      port = start_server!(500)
      {:ok, state} = Sink.Webhook.init(url: "http://127.0.0.1:#{port}/hook")

      assert event() |> Sink.Webhook.format() |> Sink.Webhook.deliver(state) ==
               {:error, {:status, 500}}

      assert_receive {:request, _request}, 5_000
    end
  end
end
