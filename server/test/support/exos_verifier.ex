defmodule Macus.TestSupport.ExOSVerifier do
  @moduledoc """
  The exOS side of `exos-assertion/1` for fixtures, written from the
  `gateway-assertions` requirements and sharing no code with
  `Macus.ExOS.Signer`. It is checked against exOS's own shared vectors, so a
  test that passes here agrees with exOS and not only with Macus.

  Failures are the contract's codes. `request_mismatch` names its field.
  """

  alias Teals.MLDSA65

  @skew 30_000
  @max_lifetime 300_000
  @max_inline 4_194_304
  @required ~w(audience body deadline gateway headers_sha256 host id issued_at key_id method path
               principal scopes target)
  @optional ~w(api_version generation tls_client_sha256)
  @covered ~w(content-encoding content-type if-match if-modified-since if-none-match if-range
              if-unmodified-since range sec-websocket-protocol upgrade x-registry-auth
              x-registry-config)
  @scopes %{"incus" => "incus.native", "docker" => "docker.engine"}
  @contexts ~w(activity catalog executions ingress journal policy socket workloads)

  @type request :: %{
          method: String.t(),
          host: String.t(),
          path: String.t(),
          headers: [{String.t(), String.t()}]
        }

  @doc "Decodes one header value and verifies its signature under the seed."
  def authenticate(_seed, nil), do: {:error, "assertion_missing"}

  def authenticate(seed, value) do
    with {:ok, claims, payload, signature} <- decode(value),
         {:ok, public} <- key(seed, claims) do
      case MLDSA65.verify(public, "exos-assertion/1\0" <> payload, signature) do
        :ok -> {:ok, claims}
        {:error, _} -> {:error, "signature_invalid"}
      end
    end
  end

  @doc "Every admission check except replay, in the contract's order."
  def admit(seed, request, now) do
    with [value] <- assertions(request.headers),
         {:ok, claims} <- authenticate(seed, value),
         :ok <- check(claims["audience"] == seed["host_id"], "wrong_audience"),
         :ok <- fresh(claims, now),
         :ok <- bound(claims, request),
         :ok <- check(claims["target"] in seed["targets"], "wrong_target"),
         :ok <- route(claims, seed["domain"]) do
      {:ok, claims}
    else
      [] -> {:error, "assertion_missing"}
      [_ | _] -> {:error, "assertion_malformed"}
      error -> error
    end
  end

  @doc "Checks the received bytes, framing and trailers against an admitted assertion."
  def body(seed, claims, headers, bytes, trailers) do
    chunked? = List.keymember?(headers, "transfer-encoding", 0)
    digest = sha256(bytes)
    length = Integer.to_string(byte_size(bytes))

    valid? =
      case claims["body"] do
        %{"streamed" => true} ->
          chunked? and trailers["exos-body-length"] == length and
            trailers["exos-body-sha256"] == digest and
            signed_body?(seed, claims, length, digest, trailers["exos-body-signature"])

        %{"length" => expected, "sha256" => ^digest} ->
          sizes = for {"content-length", size} <- headers, do: size

          not chunked? and expected == byte_size(bytes) and trailers == %{} and
            (sizes == [length] or (sizes == [] and expected == 0))

        _ ->
          false
      end

    check(valid?, "body_integrity")
  end

  defp signed_body?(_seed, _claims, _length, _digest, nil), do: false

  defp signed_body?(seed, claims, length, digest, encoded) do
    message = Enum.join(["exos-body/1", claims["id"], length, digest], <<0>>)

    with {:ok, public} <- key(seed, claims),
         {:ok, signature} <- unpadded(encoded) do
      MLDSA65.verify(public, message, signature) == :ok
    else
      _ -> false
    end
  end

  defp assertions(headers) do
    for {name, value} <- headers, String.downcase(name) == "exos-assertion", do: value
  end

  defp decode(value) do
    with true <- byte_size(value) <= 20_480,
         ["v1", payload, signature] <- String.split(value, "."),
         {:ok, payload} <- unpadded(payload),
         {:ok, signature} when byte_size(signature) in [64, 3309] <- unpadded(signature),
         {:ok, claims} when is_map(claims) <- Jason.decode(payload),
         true <- canonical(claims) == payload,
         true <- valid?(claims) do
      {:ok, claims, payload, signature}
    else
      _ -> {:error, "assertion_malformed"}
    end
  end

  defp unpadded(encoded) do
    with {:ok, bytes} <- Base.url_decode64(encoded, padding: false),
         true <- Base.url_encode64(bytes, padding: false) == encoded,
         do: {:ok, bytes}
  end

  defp valid?(claims) do
    names = Map.keys(claims)

    @required -- names == [] and names -- (@required ++ @optional) == [] and
      claims["scopes"] == claims["scopes"] |> Enum.uniq() |> Enum.sort() and
      claims["host"] == String.downcase(claims["host"]) and
      String.starts_with?(claims["path"], "/") and byte_size(claims["path"]) <= 8192 and
      valid_body?(claims["body"])
  end

  defp valid_body?(%{"streamed" => true} = body), do: map_size(body) == 1

  defp valid_body?(%{"length" => length, "sha256" => _} = body),
    do: map_size(body) == 2 and length in 0..@max_inline

  defp valid_body?(_), do: false

  defp key(seed, claims) do
    issued_at = claims["issued_at"]

    found =
      for %{"id" => gateway, "keys" => keys} <- seed["gateways"],
          gateway == claims["gateway"],
          key <- keys,
          key["key_id"] == claims["key_id"],
          issued_at >= Map.get(key, "not_before", 0),
          issued_at <= Map.get(key, "not_after", issued_at),
          do: key["public_key"]

    case found do
      [encoded] -> unpadded(encoded)
      [] -> {:error, "unknown_key"}
    end
  end

  defp fresh(%{"issued_at" => issued_at, "deadline" => deadline}, now) do
    cond do
      (deadline - issued_at) not in 1..@max_lifetime -> {:error, "assertion_lifetime_invalid"}
      issued_at > now + @skew -> {:error, "assertion_not_yet_valid"}
      now > deadline + @skew -> {:error, "assertion_expired"}
      true -> :ok
    end
  end

  defp bound(claims, request) do
    cond do
      claims["method"] != request.method -> mismatch("method")
      claims["host"] != String.downcase(request.host) -> mismatch("host")
      claims["path"] != request.path -> mismatch("path")
      claims["headers_sha256"] != headers_sha256(request.headers) -> mismatch("headers")
      true -> :ok
    end
  end

  defp mismatch(field), do: {:error, {"request_mismatch", field}}

  defp route(claims, domain) do
    label = String.replace_suffix(claims["host"], "." <> domain, "")

    cond do
      claims["host"] == domain ->
        context = claims["path"] |> String.split(["/", "?"]) |> Enum.at(1)
        check(claims["method"] == "JOIN" or context in @contexts, "unknown_route")

      scope = @scopes[label] ->
        check(scope in claims["scopes"], {"scope_missing", scope})

      true ->
        {:error, "host_not_routed"}
    end
  end

  defp check(true, _code), do: :ok
  defp check(false, code), do: {:error, code}

  @doc "The covered-header digest, computed one name at a time."
  def headers_sha256(headers) do
    headers = for {name, value} <- headers, do: {String.downcase(name), value}
    names = headers |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort()

    text =
      for name <- names, name in @covered or name =~ ~r/\Ax-(incus|docker)-/, into: "" do
        values = for {^name, value} <- headers, do: value |> trim_leading() |> trim_trailing()
        "#{name}:#{Enum.join(values, ",")}\n"
      end

    sha256(text)
  end

  defp trim_leading(<<c, rest::binary>>) when c in ~c" \t", do: trim_leading(rest)
  defp trim_leading(value), do: value

  defp trim_trailing(value) do
    if String.ends_with?(value, [" ", "\t"]),
      do: value |> binary_part(0, byte_size(value) - 1) |> trim_trailing(),
      else: value
  end

  defp canonical(map) when is_map(map) do
    members =
      map |> Enum.sort() |> Enum.map_join(",", fn {k, v} -> string(k) <> ":" <> canonical(v) end)

    "{" <> members <> "}"
  end

  defp canonical(list) when is_list(list),
    do: "[" <> Enum.map_join(list, ",", &canonical/1) <> "]"

  defp canonical(integer) when is_integer(integer), do: Integer.to_string(integer)
  defp canonical(true), do: "true"
  defp canonical(value) when is_binary(value), do: string(value)
  # Anything else has no canonical form, so it never equals the payload.
  defp canonical(_), do: "\0"

  # The contract's short escapes for control characters matter only for
  # payloads Macus cannot sign, because no field admits one.
  defp string(value) do
    escaped = value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    "\"" <> escaped <> "\""
  end

  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
