defmodule Kepler.Sink.Webhook do
  @moduledoc """
  POSTs each event as JSON to a URL.

  ## Options

    * `:url` — required. Must be `http` or `https`.
    * `:secret` — signs the body. Strongly recommended; see below.
    * `:headers` — extra headers, as `{name, value}` string pairs.
    * `:transport` — a `Kepler.Transport`. Defaults to `Kepler.Transport.Httpc`.
    * `:transport_opts` — passed through to the transport. The default one
      accepts `:timeout`, `:connect_timeout`, and `:ssl`.

  ```elixir
  config :kepler,
    sinks: [
      {Kepler.Sink.Webhook,
       url: System.fetch_env!("KEPLER_WEBHOOK_URL"),
       secret: System.fetch_env!("KEPLER_WEBHOOK_SECRET"),
       headers: [{"x-team", "payments"}]}
    ]
  ```

  ## Headers

  Every request carries `kepler-watch`, `kepler-event-id`, `kepler-severity`,
  and `kepler-schema`, so a consumer can route without parsing the body.

  ## Signing

  With a `:secret`, requests carry:

      kepler-signature: t=1754481296,v1=<hex>

  where the hex is `HMAC-SHA256(secret, "<t>.<raw body>")`. Verify against the
  **raw** body, before any JSON parsing, and reject timestamps outside a few
  minutes of now to blunt replays. In Elixir:

      def verify(secret, signature_header, raw_body) do
        ["t=" <> timestamp, "v1=" <> digest] = String.split(signature_header, ",")
        expected = Kepler.Sink.Webhook.signature(secret, timestamp, raw_body)
        Plug.Crypto.secure_compare(digest, expected) and fresh?(timestamp)
      end

  Use a constant-time comparison — `Plug.Crypto.secure_compare/2` or
  `:crypto.hash_equals/2` — not `==`.

  ## Failure

  A non-2xx response or a transport error counts as a failed delivery and the
  event is dropped. There is no retry: Kepler will not retry into a wedged
  cluster, and it has no durable queue to retry from. `Kepler.status/0` reports
  the drop count.
  """

  @behaviour Kepler.Sink

  alias Kepler.Event
  alias Kepler.Transport

  @schema "kepler.event/1"

  @impl Kepler.Sink
  def init(opts) do
    transport = Keyword.get(opts, :transport, Transport.Httpc)

    with {:ok, url} <- validate_url(Keyword.get(opts, :url)),
         :ok <- start_transport(transport) do
      {:ok,
       %{
         url: url,
         secret: Keyword.get(opts, :secret),
         headers: Keyword.get(opts, :headers, []),
         transport: transport,
         transport_opts: Keyword.get(opts, :transport_opts, [])
       }}
    end
  end

  @doc """
  Turns the event into the JSON body and the routing fields the headers need.

  Separated from `deliver/2` so the wire format is replaceable without
  reimplementing the transport, signing, and failure handling around it.
  """
  @impl Kepler.Sink
  @spec format(Event.t()) :: %{
          body: iodata(),
          id: String.t(),
          watch: String.t(),
          severity: String.t()
        }
  def format(%Event{} = event) do
    %{
      body: Event.to_json(event),
      id: event.id,
      watch: Atom.to_string(event.watch),
      severity: Atom.to_string(event.severity)
    }
  end

  @impl Kepler.Sink
  def deliver(payload, state) do
    state.url
    |> state.transport.post(headers(state, payload), payload.body, state.transport_opts)
    |> classify()
  end

  @doc """
  The signature Kepler sends for `body` at `timestamp`.

  Exposed so an Elixir consumer can verify without reimplementing the scheme.
  Compare the result in constant time.
  """
  @spec signature(String.t(), String.t(), iodata()) :: String.t()
  def signature(secret, timestamp, body) do
    payload = [timestamp, ".", body]

    :hmac
    |> :crypto.mac(:sha256, secret, payload)
    |> Base.encode16(case: :lower)
  end

  defp classify({:ok, status}) when status in 200..299, do: :ok
  defp classify({:ok, status}), do: {:error, {:status, status}}
  defp classify({:error, reason}), do: {:error, reason}

  defp headers(state, payload) do
    base = [
      {"content-type", "application/json"},
      {"user-agent", "kepler/#{Event.version()}"},
      {"kepler-schema", @schema},
      {"kepler-watch", payload.watch},
      {"kepler-severity", payload.severity},
      {"kepler-event-id", payload.id}
    ]

    base ++ signature_header(state.secret, payload.body) ++ state.headers
  end

  defp signature_header(nil, _body), do: []

  defp signature_header(secret, body) do
    timestamp = Integer.to_string(System.system_time(:second))
    [{"kepler-signature", "t=#{timestamp},v1=#{signature(secret, timestamp, body)}"}]
  end

  defp validate_url(nil), do: {:error, "a :url is required"}

  defp validate_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        {:ok, url}

      _other ->
        {:error, "invalid :url #{inspect(url)}; expected an http or https URL"}
    end
  end

  defp validate_url(other), do: {:error, "invalid :url #{inspect(other)}; expected a string"}

  defp start_transport(Transport.Httpc), do: Transport.Httpc.ensure_started()
  defp start_transport(_transport), do: :ok
end
