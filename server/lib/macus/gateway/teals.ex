defmodule Macus.Gateway.Teals do
  @moduledoc """
  The gateway's `teals` transport (`server/gateway.json` `"transport":
  "teals"`): the same certificate files, trust and ALPN as the `ssl`
  listener, on rustls through `teals`.

  `teals` takes server keys on ECDSA P-256 or P-384, Ed25519, or RSA of
  2048 to 4096 bits, and refuses others when it builds its configuration.
  Macus accepts operator keys on P-521 and RSA of any size on `ssl`, so
  such an operator certificate cannot serve on `teals`: the preflight fails
  with `{:teals_unsupported_key, name}` and never falls back to `ssl`.

  On the client side, `teals` asks for a certificate naming no CA
  (`verify: :request`) and leaves trust to the gateway, as the `ssl`
  listener's `verify_fun` does. A client certificate on P-521 reaches the
  gateway as no certificate, because the client finds no signature scheme
  the server asks for, and an RSA key under 2048 bits fails the handshake.
  `unverifiable/1` names the enrolled certificates that would lose access,
  and the server logs them when it starts on `teals`. On `ssl` it logs
  those that spell out their curve, which OTP 28 cannot read.
  """

  require Logger

  # Revocation keeps its 5 s bound, so closing may take at most 1 s to
  # flush data already accepted.
  @close_timeout 1_000

  @p256 {1, 2, 840, 10045, 3, 1, 7}
  @p384 {1, 3, 132, 0, 34}
  @p521 {1, 3, 132, 0, 35}

  @explicit_curve "ECDSA on a spelled-out curve"

  @doc """
  The `teals` configuration for the gateway's certificate and key files,
  or the reason `teals` cannot serve them.
  """
  @spec config(String.t(), String.t()) :: {:ok, Teals.Config.t()} | {:error, term()}
  def config(certfile, keyfile) do
    case Teals.config(
           certfile: certfile,
           keyfile: keyfile,
           verify: :request,
           alpn: ["http/1.1"],
           close_timeout: @close_timeout
         ) do
      {:ok, config} -> {:ok, config}
      {:error, {:unsupported_key, name}} -> {:error, {:teals_unsupported_key, name}}
      {:error, _reason} -> {:error, :teals_configuration}
    end
  rescue
    _ -> {:error, :teals_configuration}
  end

  @doc """
  The enrolled certificates `teals` cannot verify, as `{name, fingerprint,
  key}` with a description of the key: ECDSA curves other than P-256 and
  P-384 (P-521 in practice), and RSA keys under 2048 bits.
  """
  @spec unverifiable([map()]) :: [{String.t(), String.t(), String.t()}]
  def unverifiable(entries) when is_list(entries) do
    for %{"certificate" => pem, "fingerprint" => fingerprint} = entry <- entries,
        {:ok, der} <- [Macus.Proxy.Trust.der(pem)],
        {:refused, key} <- [client_key(der)] do
      {entry["name"], fingerprint, key}
    end
  end

  @doc """
  Logs the enrolled certificates (both scopes) that cannot connect on the
  gateway's transport, in one warning for each remedy: one that spells out
  its curve connects on neither transport and has to be replaced, and any
  other that `teals` refuses connects on `ssl`. Nothing when trust cannot be
  read: requests then fail closed anyway.
  """
  @spec report_unverifiable(Macus.Gateway.t()) :: :ok
  def report_unverifiable(%Macus.Gateway{config: %{transport: transport}} = gateway) do
    with {:ok, entries} <- Macus.Proxy.Trust.entries(%{state: gateway.state, uid: gateway.uid}) do
      {explicit, others} =
        entries |> unverifiable() |> Enum.split_with(&match?({_, _, @explicit_curve}, &1))

      warn(explicit, transport, "until replaced")

      if transport == :teals,
        do: warn(others, transport, "until replaced or until transport is ssl")
    end

    :ok
  rescue
    _ -> :ok
  end

  defp warn([], _transport, _remedy), do: :ok

  defp warn(refused, transport, remedy) do
    names =
      Enum.map_join(refused, "; ", fn {name, fingerprint, key} ->
        "#{name || "unnamed"} (#{String.slice(fingerprint, 0, 12)}, #{key})"
      end)

    Logger.warning(
      "The gateway runs on #{transport}, which cannot verify these enrolled certificates; " <>
        "they cannot connect #{remedy}: " <> names
    )
  end

  @doc """
  Whether `teals` verifies a client certificate's key: `:ok` or `{:refused,
  description}`.
  """
  @spec client_key(binary()) :: :ok | {:refused, String.t()}
  def client_key(der) do
    {:OTPCertificate, tbs, _, _} = :public_key.pkix_decode_cert(der, :otp)
    {:OTPSubjectPublicKeyInfo, algorithm, key} = elem(tbs, 7)

    case {algorithm, key} do
      {{:PublicKeyAlgorithm, {1, 2, 840, 10045, 2, 1}, {:namedCurve, curve}}, _}
      when curve in [@p256, @p384] ->
        :ok

      {{:PublicKeyAlgorithm, {1, 2, 840, 10045, 2, 1}, {:namedCurve, @p521}}, _} ->
        {:refused, "ECDSA P-521"}

      {{:PublicKeyAlgorithm, {1, 2, 840, 10045, 2, 1}, _}, _} ->
        {:refused, "ECDSA on an unsupported curve"}

      {_, {:RSAPublicKey, modulus, _}} ->
        bits = bit_length(modulus)
        if bits >= 2048, do: :ok, else: {:refused, "RSA #{bits}"}

      _ ->
        :ok
    end
  rescue
    _ ->
      if Macus.Proxy.Trust.explicit_curve?(der), do: {:refused, @explicit_curve}, else: :ok
  end

  defp bit_length(n) when n > 0, do: n |> :binary.encode_unsigned() |> bits()

  defp bits(<<first, rest::binary>>),
    do: byte_size(rest) * 8 + length(Integer.digits(first, 2))
end
