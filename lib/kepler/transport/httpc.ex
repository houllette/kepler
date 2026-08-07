defmodule Kepler.Transport.Httpc do
  @moduledoc """
  The default transport, built on OTP's `:httpc`.

  Chosen because it ships with Erlang and keeps Kepler's runtime dependency
  list at exactly one entry. Two details are worth knowing:

    * **It runs in its own `:httpc` profile.** Connection pools, cookies, and
      proxy settings are Kepler's, not shared with whatever the host
      application does with the default profile.

    * **TLS verification is on.** `:httpc` does not verify certificates by
      default. This transport passes `verify_peer` with the OS trust store and
      hostname checking, which is what you want when the body is a signed
      description of your production system. Override with `ssl:` in
      `transport_opts` if you have a private CA.

  Swap it out via `Kepler.Transport` if you already run an HTTP client.
  """

  @behaviour Kepler.Transport

  @profile :kepler
  @default_timeout 5_000
  @default_connect_timeout 2_000

  @doc """
  Starts Kepler's `:httpc` profile, along with `:inets` and `:ssl`.

  Called by `Kepler.Sink.Webhook` at boot, so applications that do not use the
  webhook sink never start these.
  """
  @spec ensure_started() :: :ok | {:error, term()}
  def ensure_started do
    with {:ok, _apps} <- Application.ensure_all_started(:inets),
         {:ok, _apps} <- Application.ensure_all_started(:ssl) do
      start_profile()
    end
  end

  @impl Kepler.Transport
  def post(url, headers, body, opts) do
    request = {
      String.to_charlist(url),
      for({name, value} <- headers, name != "content-type", do: charlist_header(name, value)),
      ~c"application/json",
      IO.iodata_to_binary(body)
    }

    :post
    |> :httpc.request(request, http_options(url, opts), [body_format: :binary], @profile)
    |> normalize()
  end

  defp normalize({:ok, {{_version, status, _reason}, _headers, _body}}), do: {:ok, status}
  defp normalize({:ok, {status, _body}}), do: {:ok, status}
  defp normalize({:error, reason}), do: {:error, reason}

  defp http_options(url, opts) do
    [
      timeout: Keyword.get(opts, :timeout, @default_timeout),
      connect_timeout: Keyword.get(opts, :connect_timeout, @default_connect_timeout),
      autoredirect: false,
      ssl: Keyword.get_lazy(opts, :ssl, fn -> ssl_options(url) end)
    ]
  end

  defp ssl_options(url) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 3,
      server_name_indication: String.to_charlist(URI.parse(url).host || ""),
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]
  end

  defp charlist_header(name, value), do: {String.to_charlist(name), String.to_charlist(value)}

  defp start_profile do
    case :inets.start(:httpc, profile: @profile) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
