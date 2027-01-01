defmodule Macus.Incus.Access.ListTest do
  use ExUnit.Case, async: true

  alias Macus.Incus
  alias Teals.MLDSA65

  @prefix "exos-incus-access/1" <> <<0>>

  # Exact copy of providers/exos-incus-access/test/fixtures/access-list-v1.json in
  # upmaru/exos at 954729571a7bc09e77f8b473e28228a9f1ae13d2. Public test key only.
  @vector Path.expand("../../../fixtures/access-list-v1.json", __DIR__)

  setup do
    vector = @vector |> File.read!() |> Jason.decode!()
    %{"gateways" => [%{"keys" => [%{"public_key" => raw}]}]} = vector["seed"]
    public = decode(raw)
    {:ok, key} = MLDSA65.load_key(decode(vector["test_private_pkcs8_der"]))
    assert {:ok, ^public} = MLDSA65.public_key(key)
    {:ok, vector: vector, key: key, public: public}
  end

  test "signs the same bytes as exOS and OpenSSL", ctx do
    assert length(ctx.vector["accepted"]) == 3

    for %{"canonical_payload" => payload, "list" => list} <- ctx.vector["accepted"] do
      assert {:ok, signed} = Incus.Access.List.sign(ctx.key, claims(payload))

      # Signatures can be randomized. Everything before them is the same.
      assert start(signed) == start(list)
      assert byte_size(signed) == byte_size(list)

      for text <- [signed, list] do
        assert ["v1", encoded, signature] = String.split(text, ".")
        assert decode(encoded) == payload
        assert :ok = MLDSA65.verify(ctx.public, @prefix <> payload, decode(signature))

        # Never the signature of a request.
        assert {:error, :invalid_signature} =
                 MLDSA65.verify(ctx.public, "exos-assertion/1\0" <> payload, decode(signature))
      end
    end
  end

  test "another start of the VM changes the signature and not the number", ctx do
    %{"accepted" => [%{"canonical_payload" => payload} | _], "refused" => refused} = ctx.vector
    before = claims(payload)
    {:ok, first} = Incus.Access.List.sign(ctx.key, before)
    {:ok, second} = Incus.Access.List.sign(ctx.key, %{before | start: String.duplicate("0", 32)})

    assert [%{"revision" => 12} = one, %{"revision" => 12} = two] =
             for(text <- [first, second], do: text |> payload_of() |> Jason.decode!())

    assert Map.delete(one, "start") == Map.delete(two, "start")
    assert one["start"] != two["start"]

    ["v1", _, signature] = String.split(first, ".")

    assert {:error, :invalid_signature} =
             MLDSA65.verify(ctx.public, @prefix <> payload_of(second), decode(signature))

    # What exOS calls `wrong_start` differs from the good list in the start alone.
    %{"list" => other} = Enum.find(refused, &(&1["reason"] == "wrong_start"))
    assert {:ok, signed} = Incus.Access.List.sign(ctx.key, claims(payload_of(other)))
    assert start(signed) == start(other)
  end

  test "the order of projects and fingerprints does not matter", ctx do
    claims = %{
      claims(hd(ctx.vector["accepted"])["canonical_payload"])
      | projects: ["builds", "Zeta", "agents"],
        revoked: [String.duplicate("b", 64), String.duplicate("a", 64)]
    }

    {:ok, one} = Incus.Access.List.sign(ctx.key, claims)

    {:ok, two} =
      Incus.Access.List.sign(ctx.key, %{
        claims
        | projects: Enum.reverse(claims.projects),
          revoked: Enum.reverse(claims.revoked)
      })

    assert start(one) == start(two)
    assert Jason.decode!(payload_of(one))["projects"] == ["Zeta", "agents", "builds"]
  end

  test "signs nothing that exOS would call malformed", ctx do
    good = claims(hd(ctx.vector["accepted"])["canonical_payload"])
    print = String.duplicate("a", 64)

    for changes <- [
          %{issuer: "a b"},
          %{issuer: nil},
          %{target: ""},
          %{target: "host\n"},
          %{start: String.duplicate("A", 32)},
          %{start: String.duplicate("a", 31)},
          %{start: nil},
          %{issued_at: -1},
          %{issued_at: 1.5},
          %{revision: 0},
          %{revision: "12"},
          %{revision: 9_007_199_254_740_992},
          %{generation: 0},
          %{generation: nil},
          %{projects: ["agents", "agents"]},
          %{projects: ["*"]},
          %{projects: ["a/b"]},
          %{projects: [""]},
          %{projects: ["agents\n"]},
          %{projects: [nil]},
          %{projects: "agents"},
          %{projects: Enum.map(1..65, &"p#{&1}")},
          %{revoked: [print, print]},
          %{revoked: [String.upcase(print)]},
          %{revoked: [binary_part(print, 0, 63)]},
          %{revoked: nil}
        ],
        do:
          assert(
            {changes, Incus.Access.List.sign(ctx.key, Map.merge(good, changes))} ==
              {changes, {:error, :invalid_list}}
          )

    for field <- Map.keys(good),
        do:
          assert(
            Incus.Access.List.sign(ctx.key, Map.delete(good, field)) == {:error, :invalid_list}
          )

    # The longest list fits: 64 names of 255 bytes and 64 fingerprints.
    longest = %{
      good
      | projects: for(n <- 1..64, do: String.pad_leading("#{n}", 255, "p")),
        revoked: for(n <- 1..64, do: String.pad_leading("#{n}", 64, "0"))
    }

    assert {:ok, text} = Incus.Access.List.sign(ctx.key, longest)
    assert byte_size(text) in 30_000..65_536
  end

  defp claims(payload) do
    claims = Jason.decode!(payload)

    for name <- ~w(issuer target issued_at start revision generation projects revoked)a,
        into: %{},
        do: {name, claims[Atom.to_string(name)]}
  end

  # A list without its signature.
  defp start(text), do: text |> String.split(".") |> Enum.take(2)
  defp payload_of(text), do: text |> String.split(".") |> Enum.at(1) |> decode()
  defp decode(text), do: Base.url_decode64!(text, padding: false)
end
