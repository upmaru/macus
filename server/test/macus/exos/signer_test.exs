defmodule Macus.ExOS.SignerTest do
  use ExUnit.Case, async: true

  alias Macus.ExOS.Signer
  alias Macus.TestSupport.ExOSVerifier
  alias Teals.MLDSA65

  # Exact copy from upmaru/exos test/fixtures. Public test key only.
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

  test "a streamed body ends with the same record as ExOS and OpenSSL", ctx do
    {:ok, _, stream} = Signer.sign(ctx.key, ctx.claims, ctx.headers, :streamed)
    <<first, rest::binary>> = body = decode(ctx.v["body"])
    {:ok, record} = stream |> Signer.update(<<first>>) |> Signer.update(rest) |> Signer.finish()
    message = "exos-body/1\0" <> ctx.claims["id"] <> "\0#{byte_size(body)}\0" <> digest(body)
    other = String.replace(message, ctx.claims["id"], ctx.v["other_assertion_id"])

    # Signatures can be randomized. Everything before them is the same.
    <<start::binary-56, _::binary>> = valid = decode(ctx.v["end_records"]["valid"])

    for record <- [record, valid] do
      assert <<^start::binary, signature::binary-3_309>> = record
      assert :ok = MLDSA65.verify(ctx.public, message, signature)
      assert {:error, :invalid_signature} = MLDSA65.verify(ctx.public, other, signature)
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

  test "the fixture verifier agrees with the shared vectors", ctx do
    seed = ctx.v["seed"]
    claims = Jason.decode!(ctx.v["canonical_payload"])
    request = request(ctx, ctx.v["assertion"])
    body = decode(ctx.v["body"])
    chunked = [{"transfer-encoding", "chunked"}]
    records = Map.new(ctx.v["end_records"], fn {name, record} -> {name, decode(record)} end)
    valid = records["valid"]

    assert {:ok, ^claims} = ExOSVerifier.admit(seed, request, claims["issued_at"])
    assert {:ok, ^body} = ExOSVerifier.body(seed, claims, chunked, body <> valid, %{})

    invalid = request(ctx, ctx.v["invalid_assertion"])
    assert {:error, "signature_invalid"} = ExOSVerifier.admit(seed, invalid, claims["issued_at"])
    other = %{claims | "id" => ctx.v["other_assertion_id"]}

    assert {:ok, ^body} =
             ExOSVerifier.body(seed, other, chunked, body <> records["other_assertion"], %{})

    for {claims, framing, bytes, trailers} <- [
          {claims, chunked, body <> records["wrong_length"], %{}},
          {claims, chunked, body <> records["changed_digest"], %{}},
          {claims, chunked, body <> records["other_assertion"], %{}},
          {other, chunked, body <> valid, %{}},
          {claims, chunked, "x" <> body <> valid, %{}},
          {claims, chunked, body, %{}},
          {claims, chunked, body <> binary_part(valid, 0, 3_364), %{}},
          {claims, chunked, body <> valid <> "x", %{}},
          {claims, chunked, body <> valid, %{"exos-body-length" => "13"}},
          {claims, [{"content-length", "3378"}], body <> valid, %{}}
        ] do
      assert {:error, "body_integrity"} =
               ExOSVerifier.body(seed, claims, framing, bytes, trailers)
    end
  end

  test "the fixture verifier admits what Macus signs and refuses every change", ctx do
    seed = ctx.v["seed"]
    now = ctx.claims["issued_at"]
    {:ok, header, stream} = Signer.sign(ctx.key, ctx.claims, ctx.headers, :streamed)
    request = request(ctx, header)
    assert {:ok, claims} = ExOSVerifier.admit(seed, request, now)

    {:ok, record} = stream |> Signer.update("ab") |> Signer.update("c") |> Signer.finish()
    chunked = [{"transfer-encoding", "chunked"}]
    assert {:ok, "abc"} = ExOSVerifier.body(seed, claims, chunked, "abc" <> record, %{})

    for {field, changed} <- [
          {"method", %{request | method: "DELETE"}},
          {"host", %{request | host: "docker.macus.internal"}},
          {"path", %{request | path: request.path <> "?all=1"}},
          {"headers", %{request | headers: [{"range", "bytes=0-1"} | request.headers]}}
        ] do
      assert {:error, {"request_mismatch", ^field}} = ExOSVerifier.admit(seed, changed, now)
    end

    deadline = ctx.claims["deadline"]
    assert {:error, "assertion_expired"} = ExOSVerifier.admit(seed, request, deadline + 30_001)

    assert {:error, "assertion_not_yet_valid"} =
             ExOSVerifier.admit(seed, request, now - 30_001)

    {:ok, other, _} = MLDSA65.generate_key()
    {:ok, forged, _} = Signer.sign(other, ctx.claims, ctx.headers, :streamed)

    assert {:error, "signature_invalid"} =
             ExOSVerifier.admit(seed, request(ctx, forged), now)
  end

  test "an inline assertion covers the body's length, bytes and framing", ctx do
    seed = ctx.v["seed"]
    now = ctx.claims["issued_at"]
    sized = &[{"content-length", Integer.to_string(&1)}]

    {:ok, header, nil} = Signer.sign(ctx.key, ctx.claims, ctx.headers, "abc")
    assert {:ok, claims} = ExOSVerifier.admit(seed, request(ctx, header), now)
    assert {:ok, "abc"} = ExOSVerifier.body(seed, claims, sized.(3), "abc", %{})

    for {framing, bytes, trailers} <- [
          {sized.(3), "abd", %{}},
          {sized.(2), "ab", %{}},
          {sized.(4), "abcd", %{}},
          {sized.(4), "abc", %{}},
          {[], "abc", %{}},
          {[{"transfer-encoding", "chunked"}], "abc", %{}},
          {sized.(3), "abc", %{"exos-body-length" => "3"}}
        ] do
      assert {:error, "body_integrity"} =
               ExOSVerifier.body(seed, claims, framing, bytes, trailers)
    end

    {:ok, header, nil} = Signer.sign(ctx.key, ctx.claims, ctx.headers, "")
    assert {:ok, empty} = ExOSVerifier.admit(seed, request(ctx, header), now)
    assert {:ok, ""} = ExOSVerifier.body(seed, empty, [], "", %{})
    assert {:error, "body_integrity"} = ExOSVerifier.body(seed, empty, sized.(1), "a", %{})
  end

  test "the payload stays canonical for quotes, backslashes and characters beyond ASCII", ctx do
    path = "/1.0/files?path=\"a\\b\"/é\u2028\x7f🙂"
    claims = %{ctx.claims | "path" => path}
    {:ok, header, nil} = Signer.sign(ctx.key, claims, [], "")
    assert {:ok, %{"path" => ^path}} = ExOSVerifier.authenticate(ctx.v["seed"], header)
  end

  test "refuses to sign while a client's exos header remains", ctx do
    for name <- ["exos-assertion", "Exos-Principal"] do
      assert {:error, :reserved_header} =
               Signer.sign(ctx.key, ctx.claims, [{name, "forged"} | ctx.headers], "")
    end
  end

  defp request(ctx, header) do
    %{
      method: ctx.claims["method"],
      host: ctx.claims["host"],
      path: ctx.claims["path"],
      headers: [{"exos-assertion", header} | ctx.headers]
    }
  end

  defp decode(encoded), do: Base.url_decode64!(encoded, padding: false)
  defp digest(bytes), do: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
end
