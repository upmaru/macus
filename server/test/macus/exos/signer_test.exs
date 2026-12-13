defmodule Macus.ExOS.SignerTest do
  use ExUnit.Case, async: true

  alias Macus.ExOS.Signer
  alias Teals.MLDSA65

  # Exact copy from upmaru/exos@1d98bd0 test/fixtures. Public test key only.
  setup do
    vector =
      Path.expand("../../fixtures/gateway-assertion-v1.json", __DIR__)
      |> File.read!()
      |> Jason.decode!()

    %{"gateways" => [%{"keys" => [%{"public_key" => raw}]}]} = vector["seed"]
    public = decode(raw)
    {:ok, key} = MLDSA65.load_key(decode(vector["test_private_pkcs8_der"]))
    assert {:ok, ^public} = MLDSA65.public_key(key)
    headers = for [name, value] <- vector["headers"], do: {name, value}
    claims = Jason.decode!(vector["canonical_payload"]) |> Map.drop(["headers_sha256", "body"])
    {:ok, v: vector, key: key, public: public, claims: claims, headers: headers}
  end

  test "signs the same canonical bytes as ExOS and OpenSSL", ctx do
    {:ok, signed, _} = Signer.sign(ctx.key, ctx.claims, ctx.headers, :streamed)

    for header <- [signed, ctx.v["assertion"]] do
      ["v1", payload, signature] = String.split(header, ".")
      assert decode(payload) == ctx.v["canonical_payload"]

      assert :ok =
               MLDSA65.verify(
                 ctx.public,
                 "exos-assertion/1\0" <> decode(payload),
                 decode(signature)
               )
    end

    ["v1", payload, bad] = String.split(ctx.v["invalid_assertion"], ".")

    assert {:error, :invalid_signature} =
             MLDSA65.verify(ctx.public, "exos-assertion/1\0" <> decode(payload), decode(bad))
  end

  test "streaming binds the complete body to the original assertion", ctx do
    {:ok, _, stream} = Signer.sign(ctx.key, ctx.claims, ctx.headers, :streamed)
    <<first, rest::binary>> = decode(ctx.v["body"])
    {:ok, trailers} = stream |> Signer.update(<<first>>) |> Signer.update(rest) |> Signer.finish()
    length = trailers["exos-body-length"]
    digest = trailers["exos-body-sha256"]
    assert length == ctx.v["trailers"]["exos-body-length"]
    assert digest == ctx.v["trailers"]["exos-body-sha256"]

    for source <- [trailers, ctx.v["trailers"]] do
      signature = decode(source["exos-body-signature"])
      suffix = "\0" <> length <> "\0" <> digest

      assert :ok =
               MLDSA65.verify(
                 ctx.public,
                 "exos-body/1\0" <> ctx.claims["id"] <> suffix,
                 signature
               )

      assert {:error, :invalid_signature} =
               MLDSA65.verify(
                 ctx.public,
                 "exos-body/1\0" <> ctx.v["invalid_trailer_assertion_id"] <> suffix,
                 signature
               )
    end
  end

  test "inline binding uses exact bytes, repeated header order and sorted unique scopes", ctx do
    claims = Map.put(ctx.claims, "scopes", ["workloads.read", "incus.native", "incus.native"])
    headers = [{"If-Match", " b "}, {"if-match", "a"}, {"Cookie", "ignored"}]
    body = <<0, 255>>
    assert {:ok, signed, nil} = Signer.sign(ctx.key, claims, headers, body)
    ["v1", payload, _] = String.split(signed, ".")
    parsed = payload |> decode() |> Jason.decode!()
    assert parsed["body"] == %{"length" => 2, "sha256" => digest(body)}
    assert parsed["headers_sha256"] == digest("if-match:b,a\n")
    assert parsed["scopes"] == ["incus.native", "workloads.read"]
  end

  test "refuses invalid lifetimes, untrusted digest fields and oversized inline bodies", ctx do
    for claims <- [
          Map.put(ctx.claims, "deadline", ctx.claims["issued_at"]),
          Map.put(ctx.claims, "headers_sha256", "injected"),
          Map.put(ctx.claims, "path", "/bad path"),
          Map.put(ctx.claims, "scopes", ["invalid.scope."]),
          Map.put(ctx.claims, "generation", -1),
          Map.put(ctx.claims, "principal", "bad principal"),
          Map.put(ctx.claims, "body", %{"streamed" => true})
        ] do
      assert {:error, :invalid_claims} = Signer.sign(ctx.key, claims, [], "")
    end

    assert {:error, :invalid_body} =
             Signer.sign(ctx.key, ctx.claims, [], :binary.copy("a", 4_194_305))
  end

  defp decode(encoded), do: Base.url_decode64!(encoded, padding: false)
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
