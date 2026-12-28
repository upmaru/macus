defmodule Macus.ExOS.Signer do
  @moduledoc """
  Signs the trusted gateway's final request metadata and exact outgoing bytes.

  The relay supplies authenticated claims, including a fresh ID and deadline,
  after choosing the canonical host and stripping client-supplied ExOS headers.
  The signer refuses any `exos-*` header that is left, so a missed one cannot
  travel beside the signature. It computes both digests. For streams, keep
  the returned context with the request until all bytes have been sent.
  """

  alias Teals.MLDSA65

  @covered ~w(content-encoding content-type if-match if-modified-since if-none-match
              if-range if-unmodified-since range sec-websocket-protocol upgrade
              x-registry-auth x-registry-config)
  @required ~w(audience deadline gateway host id issued_at key_id method path principal scopes target)
  @optional ~w(api_version generation tls_client_sha256)
  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @fields %{
    "id" => ~r/\A[A-Za-z0-9_-]{16,128}\z/,
    "principal" => ~r/\A[A-Za-z0-9._:@\/+-]{1,256}\z/,
    "method" => ~r/\A[A-Z][A-Z0-9_-]{0,31}\z/,
    "host" => ~r/\A[a-z0-9.-]{1,253}(:[0-9]{1,5})?\z/,
    "tls_client_sha256" => ~r/\A[0-9a-f]{64}\z/
  }

  @doc "Signs claims from the relay, computing the body and headers from the outgoing request."
  def sign(key, claims, headers, body) do
    with :ok <- validate(claims),
         :ok <- unreserved(headers),
         {:ok, descriptor} <- describe(body),
         {:ok, payload} <- payload(claims, headers, descriptor),
         {:ok, signature} <- MLDSA65.sign(key, "exos-assertion/1\0" <> payload) do
      header = "v1." <> encode(payload) <> "." <> encode(signature)
      stream = if body == :streamed, do: {key, claims["id"], :crypto.hash_init(:sha256), 0}
      {:ok, header, stream}
    end
  end

  @doc "Accumulates the bytes sent upstream without retaining the body."
  def update({key, id, hash, count}, bytes) when is_binary(bytes) do
    {key, id, :crypto.hash_update(hash, bytes), count + byte_size(bytes)}
  end

  @doc "The number of bytes accumulated so far."
  def sent({_key, _id, _hash, count}), do: count

  @doc """
  The end record: the last 3,365 bytes of a streamed body. It signs the final
  count and digest with the original assertion's key and ID.
  """
  def finish({key, id, hash, count}) do
    digest = :crypto.hash_final(hash)
    message = "exos-body/1\0" <> id <> "\0" <> Integer.to_string(count) <> "\0" <> hex(digest)

    with {:ok, signature} <- MLDSA65.sign(key, message),
         do:
           {:ok,
            <<"exos-body-end/1\0", count::unsigned-big-64, digest::binary, signature::binary>>}
  end

  defp validate(claims) do
    with true <- Enum.all?(@required, &Map.has_key?(claims, &1)),
         [] <- Map.keys(claims) -- (@required ++ @optional),
         true <- Enum.all?(claims, &valid_field?/1),
         true <- (claims["deadline"] - claims["issued_at"]) in 1..300_000 do
      :ok
    else
      _ -> {:error, :invalid_claims}
    end
  end

  defp valid_field?({"scopes", scopes}) do
    is_list(scopes) and length(scopes) <= 64 and
      Enum.all?(
        scopes,
        &(is_binary(&1) and Regex.match?(~r/\A[a-z0-9_-]+(\.[a-z0-9_-]+)*\z/, &1))
      )
  end

  defp valid_field?({name, value}) when name in ~w(generation issued_at deadline),
    do: is_integer(value) and value in 0..9_007_199_254_740_991

  defp valid_field?({"path", path}) do
    is_binary(path) and byte_size(path) <= 8192 and String.valid?(path) and
      String.starts_with?(path, "/") and not Regex.match?(~r/[\x00-\x20]/, path)
  end

  defp valid_field?({name, value}),
    do: is_binary(value) and Regex.match?(Map.get(@fields, name, @identifier), value)

  defp unreserved(headers) do
    if Enum.any?(headers, fn {k, _} ->
         String.starts_with?(String.downcase(k, :ascii), "exos-")
       end),
       do: {:error, :reserved_header},
       else: :ok
  end

  defp describe(:streamed), do: {:ok, %{"streamed" => true}}

  defp describe(bytes) when is_binary(bytes) and byte_size(bytes) <= 4_194_304,
    do: {:ok, %{"length" => byte_size(bytes), "sha256" => digest(bytes)}}

  defp describe(_), do: {:error, :invalid_body}

  # Both objects have fixed ASCII keys. Sorting each gives canonical key
  # order, and the admitted strings have no control characters.
  defp payload(claims, headers, descriptor) do
    bytes =
      claims
      |> Map.update!("scopes", &(&1 |> Enum.uniq() |> Enum.sort()))
      |> Map.put("body", ordered(descriptor))
      |> Map.put("headers_sha256", headers_digest(headers))
      |> ordered()
      |> Jason.encode!()

    # v1. + payload + . + the unpadded 3309-byte ML-DSA-65 signature
    if 4 + div(4 * byte_size(bytes) + 2, 3) + 4412 <= 20_480,
      do: {:ok, bytes},
      else: {:error, :assertion_too_large}
  end

  defp headers_digest(headers) do
    headers
    |> Enum.map(fn {k, v} -> {String.downcase(k, :ascii), v} end)
    |> Enum.filter(fn {k, _} ->
      k in @covered or String.starts_with?(k, ["x-incus-", "x-docker-"])
    end)
    |> Enum.group_by(&elem(&1, 0), fn {_, v} -> String.replace(v, ~r/\A[ \t]+|[ \t]+\z/, "") end)
    |> Enum.sort()
    |> Enum.map(fn {name, values} -> [name, ":", Enum.intersperse(values, ","), "\n"] end)
    |> digest()
  end

  defp ordered(map), do: Jason.OrderedObject.new(Enum.sort(map))
  defp digest(data), do: hex(:crypto.hash(:sha256, data))
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)
  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
