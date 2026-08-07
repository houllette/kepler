defmodule Kepler.SinkTest do
  use ExUnit.Case, async: true

  alias Kepler.Event
  alias Kepler.Sink
  alias Kepler.Watch

  defp event do
    Event.new(
      Watch.new(
        name: :checkout_latency,
        source: {:telemetry, [:my_app, :checkout, :stop]},
        tier: 1,
        severity: :critical,
        measure: %{key: :duration, aggregate: {:percentile, 99}}
      ),
      :firing,
      %{value: 2_431, prev: 1_980, delta: 451, rate: 451.0, window_ms: 1_000}
    )
  end

  describe "Kepler.Sink.build/1" do
    test "installs named sinks in declaration order" do
      handler = &Function.identity/1

      assert {:ok, [ops, siem]} =
               Sink.build(
                 ops: {Sink.Callback, handler: handler},
                 siem: {Sink.Callback, handler: handler}
               )

      assert ops.name == :ops
      assert siem.name == :siem
      assert ops.module == Sink.Callback
    end

    test "records whether a sink formats its own payload" do
      assert {:ok, [webhook, callback]} =
               Sink.build(
                 hook: {Sink.Webhook, url: "https://example.test/x"},
                 cb: {Sink.Callback, handler: &Function.identity/1}
               )

      assert webhook.formats? == true
      assert callback.formats? == false
    end

    test "reports which sink failed to initialise, by name" do
      assert {:error, message} = Sink.build(broken: {Sink.Webhook, url: "not-a-url"})

      assert message =~ ":broken"
      assert message =~ "Kepler.Sink.Webhook"
    end

    test "rejects the unnamed list form rather than treating a module as a name" do
      assert {:error, message} = Sink.build([{Sink.Webhook, url: "https://example.test/x"}])

      assert message =~ "must be named"
    end
  end

  describe "Kepler.Sink.route/2" do
    setup do
      handler = &Function.identity/1

      {:ok, sinks} =
        Sink.build(
          ops: {Sink.Callback, handler: handler},
          siem: {Sink.Callback, handler: handler}
        )

      {:ok, sinks: sinks}
    end

    test "sends a watch with no declared sinks to all of them", %{sinks: sinks} do
      assert Enum.map(Sink.route(sinks, :all), & &1.name) == [:ops, :siem]
    end

    test "narrows to the named sinks", %{sinks: sinks} do
      assert Enum.map(Sink.route(sinks, [:siem]), & &1.name) == [:siem]
    end

    test "ignores names that are not installed", %{sinks: sinks} do
      assert Sink.route(sinks, [:nope]) == []
    end
  end

  describe "Kepler.Sink.Callback" do
    test "delivers the event itself, having no format/1" do
      test = self()
      {:ok, state} = Sink.Callback.init(handler: &send(test, {:got, &1}))

      assert Sink.Callback.deliver(event(), state) == :ok
      assert_receive {:got, %Event{watch: :checkout_latency}}
    end

    test "delivers to a module and function" do
      {:ok, state} = Sink.Callback.init(handler: {__MODULE__, :capture})

      assert Sink.Callback.deliver(event(), state) == :ok
      assert_receive {:captured, %Event{}}
    end

    test "rejects a handler it cannot call" do
      assert {:error, _reason} = Sink.Callback.init(handler: :nope)
      assert {:error, _reason} = Sink.Callback.init(handler: {__MODULE__, :missing})
      assert {:error, _reason} = Sink.Callback.init([])
    end

    test "surfaces a raising handler as a delivery error rather than crashing" do
      {:ok, state} = Sink.Callback.init(handler: fn _event -> raise "boom" end)

      assert {:error, _reason} = Sink.Callback.deliver(event(), state)
    end
  end

  def capture(event), do: send(self(), {:captured, event})

  describe "Kepler.Sink.Webhook" do
    setup do
      {:ok, state} =
        Sink.Webhook.init(
          url: "https://hooks.example.test/kepler",
          transport: Kepler.FakeTransport,
          headers: [{"x-team", "payments"}],
          secret: "shhh"
        )

      {:ok, state: state}
    end

    defp post(event, state) do
      event |> Sink.Webhook.format() |> Sink.Webhook.deliver(state)
    end

    test "format/1 produces the body and the routing fields the headers need" do
      payload = Sink.Webhook.format(event())

      assert JSON.decode!(IO.iodata_to_binary(payload.body))["watch"] == "checkout_latency"
      assert payload.watch == "checkout_latency"
      assert payload.severity == "critical"
      assert is_binary(payload.id)
    end

    test "posts a JSON body to the configured url", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:ok, 200})

      assert post(event(), state) == :ok

      assert_receive {:posted, url, headers, body}
      assert url == "https://hooks.example.test/kepler"
      assert {_key, "application/json"} = List.keyfind(headers, "content-type", 0)
      assert JSON.decode!(IO.iodata_to_binary(body))["watch"] == "checkout_latency"
    end

    test "passes through configured headers", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:ok, 204})
      post(event(), state)

      assert_receive {:posted, _url, headers, _body}
      assert List.keyfind(headers, "x-team", 0) == {"x-team", "payments"}
    end

    test "lets a consumer route on watch and severity without parsing", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:ok, 200})
      post(event(), state)

      assert_receive {:posted, _url, headers, _body}
      assert List.keyfind(headers, "kepler-watch", 0) == {"kepler-watch", "checkout_latency"}
      assert List.keyfind(headers, "kepler-severity", 0) == {"kepler-severity", "critical"}
    end

    test "signs the body when a secret is configured", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:ok, 200})
      post(event(), state)

      assert_receive {:posted, _url, headers, body}
      assert {_key, "t=" <> rest} = List.keyfind(headers, "kepler-signature", 0)
      assert [timestamp, "v1=" <> digest] = String.split(rest, ",")

      assert digest == Sink.Webhook.signature("shhh", timestamp, IO.iodata_to_binary(body))
    end

    test "omits the signature when no secret is configured" do
      {:ok, state} =
        Sink.Webhook.init(url: "https://hooks.example.test/x", transport: Kepler.FakeTransport)

      Kepler.FakeTransport.expect(self(), {:ok, 200})
      post(event(), state)

      assert_receive {:posted, _url, headers, _body}
      assert List.keyfind(headers, "kepler-signature", 0) == nil
    end

    test "treats a non-2xx response as a delivery error", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:ok, 500})

      assert {:error, {:status, 500}} = post(event(), state)
    end

    test "passes a transport error through", %{state: state} do
      Kepler.FakeTransport.expect(self(), {:error, :econnrefused})

      assert {:error, :econnrefused} = post(event(), state)
    end

    test "rejects a url that is not http" do
      assert {:error, _reason} = Sink.Webhook.init(url: "ftp://example.test")
    end

    test "requires a url" do
      assert {:error, _reason} = Sink.Webhook.init([])
    end
  end

  describe "Kepler.Sink.Webhook.signature/3" do
    test "is stable and depends on every input" do
      base = Sink.Webhook.signature("secret", "1000", "body")

      assert base == Sink.Webhook.signature("secret", "1000", "body")
      assert base != Sink.Webhook.signature("other", "1000", "body")
      assert base != Sink.Webhook.signature("secret", "1001", "body")
      assert base != Sink.Webhook.signature("secret", "1000", "other")
    end

    test "is lowercase hex of an HMAC-SHA256 over timestamp and body" do
      signature = Sink.Webhook.signature("secret", "1000", "body")

      assert signature ==
               Base.encode16(:crypto.mac(:hmac, :sha256, "secret", "1000.body"), case: :lower)
    end
  end
end
