defmodule Macus.ExOS.SealTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.ExOS.{Seal, XWing}

  # Exact copy of upmaru/exos test/fixtures/exos-seal-v1.json at
  # 2907257894ef03ae7efde2b8863ea046ab02ebda. Apple's CryptoKit made it. The key
  # is a public test key.
  @fixture Path.expand("../../fixtures/exos-seal-v1.json", __DIR__)
  @external_resource @fixture
  @fixture_sha256 "5f23d34af423cfbe977f73c781241fbbf8459f227ac47c6a8927a2c6a34f8123"
  @vector @fixture |> File.read!() |> Jason.decode!()

  @unreadable {:error, :content_unreadable}
  @refused {:error, :recipient_not_post_quantum}
  @context "journal/host/019b4a5e-0000-7000-8000-000000000001"

  setup_all do
    {:ok, key: XWing.generate_key()}
  end

  describe "exOS's vector" do
    test "is the unchanged file" do
      digest = :crypto.hash(:sha256, File.read!(@fixture))
      assert Base.encode16(digest, case: :lower) == @fixture_sha256
    end

    test "opens to its plaintext, and only with its context" do
      key = vector_key()
      assert Seal.open(key, @vector["context"], @vector["envelope"]) == {:ok, field("plaintext")}
      assert Seal.open(key, @vector["context"] <> "1", @vector["envelope"]) == @unreadable
    end

    test "has a public key that matches both private parts and the seed" do
      <<mlkem_public::binary-size(1184), x25519_public::binary-size(32)>> = field("public_key")

      # The first 64 bytes make the ML-KEM key, the last 32 are the X25519 key.
      <<_::binary-size(32), rejection::binary-size(32), x25519::binary-size(32)>> =
        :crypto.hash_xof(:shake256, field("seed"), 768)

      # FIPS 203: the public key, its hash and the rejection value end the expanded key.
      digest = :crypto.hash(:sha3_256, mlkem_public)

      assert <<_::binary-size(1152), ^mlkem_public::binary-size(1184), ^digest::binary-size(32),
               ^rejection::binary-size(32)>> = field("mlkem_decapsulation_key")

      assert {^x25519_public, ^x25519} = :crypto.generate_key(:ecdh, :x25519, x25519)
    end

    test "has a key that also opens what Macus seals to it" do
      {:ok, envelope} = Seal.seal(field("public_key"), @context, "sealed by Macus")
      assert Seal.open(vector_key(), @context, envelope) == {:ok, "sealed by Macus"}
    end
  end

  test "opens content from 0 bytes to 4 MiB", %{key: key} do
    for size <- [0, 1, 2, 3, 15, 16, 17, 65_536, 4_194_303, 4_194_304] do
      content = :crypto.strong_rand_bytes(size)
      {:ok, envelope} = Seal.seal(key.public_key, @context, content)
      assert {:ok, opened} = Seal.open(key, @context, envelope)
      assert opened == content, "#{size} bytes"
    end
  end

  test "refuses content over 4 MiB in both directions", %{key: key} do
    content = :binary.copy(<<0>>, 4_194_305)

    error =
      assert_raise ArgumentError, fn -> Seal.seal(key.public_key, @context, content) end

    assert Exception.message(error) =~ "up to 4 MiB"

    # Sealed by hand, so only the size is wrong. One byte less opens.
    assert {:ok, _} =
             Seal.open(key, @context, seal_by_hand(key, binary_part(content, 1, 4_194_304)))

    assert Seal.open(key, @context, seal_by_hand(key, content)) == @unreadable
  end

  test "every envelope has its own encapsulation, nonce and ciphertext", %{key: key} do
    [first, second] =
      for _ <- 1..2 do
        {:ok, envelope} = Seal.seal(key.public_key, @context, "same")
        assert ["exos-seal/1" | parts] = String.split(envelope, ".")
        assert [1120, 12, 20] = Enum.map(parts, &byte_size(decode(&1)))
        parts
      end

    for {a, b} <- Enum.zip(first, second), do: refute(a == b)
  end

  test "every failure is the same error, and no log has a secret", %{key: key} do
    content = "marker-contents"
    {:ok, envelope} = Seal.seal(key.public_key, @context, content)
    assert Seal.open(key, @context, envelope) == {:ok, content}

    log =
      capture_log(fn ->
        for {name, {key, context, envelope}} <- failures(key, envelope) do
          assert {name, Seal.open(key, context, envelope)} == {name, @unreadable}
        end
      end)

    # Other tests can log meanwhile, so this looks for the secrets.
    for secret <- secrets(key, content, envelope), do: refute(log =~ secret)
  end

  test "neither inspecting a key nor an exception shows a key, content or an envelope", ctx do
    key = ctx.key
    content = "marker-contents"
    {:ok, envelope} = Seal.seal(key.public_key, @context, content)

    assert inspect(key) == "#Macus.ExOS.XWing<...>"

    raised =
      for {context, content} <- [
            {@context, {:not_binary, content}},
            {nil, content},
            {@context, content <> :binary.copy(<<0>>, 4_194_304)}
          ] do
        try do
          Seal.seal(key.public_key, context, content)
        rescue
          error -> Exception.format(:error, error, __STACKTRACE__) <> inspect(__STACKTRACE__)
        end
      end

    # A process that ends with such an exception writes it to the log.
    log =
      capture_log(fn ->
        {:ok, pid} = Task.start(fn -> Seal.seal(key.public_key, @context, [content]) end)
        monitor = Process.monitor(pid)
        assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000
        Logger.flush()
      end)

    assert log =~ "the context and the content must be binaries"

    for text <- [log | raised],
        secret <- secrets(key, content, envelope),
        do: refute(text =~ secret)
  end

  describe "a provider key" do
    # exOS has no vector for one yet (adopt-post-quantum-crypto 3.2).
    test "opens only for the provider ID it was sealed for", %{key: key} do
      {:ok, envelope} = Seal.seal(key.public_key, "anthropic-main", "provider key")
      assert Seal.open(key, "anthropic-main", envelope) == {:ok, "provider key"}

      for other <- ["anthropic-mai", "anthropic-main2", "Anthropic-main", "openai", ""] do
        assert Seal.open(key, other, envelope) == @unreadable
      end
    end

    test "is sealed again for a new recipient key", %{key: old} do
      new = XWing.generate_key()
      {:ok, before} = Seal.seal(old.public_key, "anthropic-main", "provider key")
      {:ok, again} = Seal.seal(new.public_key, "anthropic-main", "provider key")

      assert Seal.open(new, "anthropic-main", again) == {:ok, "provider key"}
      assert Seal.open(new, "anthropic-main", before) == @unreadable
      assert Seal.open(old, "anthropic-main", again) == @unreadable
    end

    test "is not sealed to a recipient without a valid X-Wing key", %{key: key} do
      <<mlkem::binary-size(1184), x25519::binary-size(32)>> = key.public_key
      {p256, _} = :crypto.generate_key(:ecdh, :secp256r1)

      for {name, recipient} <- [
            {"X25519 alone", x25519},
            {"P-256", p256},
            {"ML-KEM-768 alone", mlkem},
            {"one byte short", binary_part(key.public_key, 0, 1215)},
            {"one byte long", key.public_key <> <<0>>},
            {"ML-KEM values above the modulus", :binary.copy(<<255>>, 1184) <> x25519},
            {"an X25519 point of low order", mlkem <> <<0::256>>},
            {"still encoded", Base.url_encode64(key.public_key, padding: false)},
            {"empty", ""},
            {"nothing", nil}
          ] do
        assert {name, Seal.seal(recipient, "anthropic-main", "provider key")} == {name, @refused}
      end
    end
  end

  # As text, as bytes and as Elixir prints them.
  defp secrets(key, content, envelope) do
    parts = [key.public_key, key.mlkem768, key.x25519]
    printed = for part <- parts, do: part |> inspect(limit: 8) |> String.trim_trailing(", ...>>")
    bytes = for part <- parts, do: binary_part(part, 0, 16)
    [content, envelope, binary_part(envelope, 12, 32)] ++ printed ++ bytes
  end

  defp failures(key, envelope) do
    [version, encapsulation, nonce, sealed] = parts = String.split(envelope, ".")
    other = XWing.generate_key()
    join = &Enum.join(&1, ".")
    replace = fn index, part -> parts |> List.replace_at(index, part) |> join.() end

    cut = fn part, bytes ->
      encode(binary_part(decode(part), 0, byte_size(decode(part)) - bytes))
    end

    keys = [
      {"another key", other},
      {"another ML-KEM part", %{key | mlkem768: other.mlkem768}},
      {"another X25519 part", %{key | x25519: other.x25519}},
      {"another public key", %{key | public_key: other.public_key}},
      {"a short ML-KEM part", %{key | mlkem768: binary_part(key.mlkem768, 0, 2399)}},
      {"a short X25519 part", %{key | x25519: binary_part(key.x25519, 0, 31)}},
      {"a short public key", %{key | public_key: binary_part(key.public_key, 0, 1215)}},
      {"parts that are no binaries", %{key | mlkem768: nil, x25519: :none}},
      {"no key", nil}
    ]

    contexts = [
      {"another content ID", String.replace_suffix(@context, "1", "2")},
      {"another host", String.replace(@context, "host", "other")},
      {"an empty context", ""},
      {"no context", nil}
    ]

    envelopes =
      [
        {"version 2", replace.(0, "exos-seal/2")},
        {"version 11", replace.(0, "exos-seal/11")},
        {"upper case version", replace.(0, String.upcase(version))},
        {"no version", join.([encapsulation, nonce, sealed])},
        {"three parts", join.([version, encapsulation, nonce])},
        {"three parts and a dot", join.([version, encapsulation, nonce, ""])},
        {"five parts", envelope <> ".AAAA"},
        {"a dot at the end", envelope <> "."},
        {"space around it", " " <> envelope},
        {"a line end", envelope <> "\n"},
        {"padding on the encapsulation", replace.(1, encapsulation <> "==")},
        {"padding on the nonce", replace.(2, nonce <> "=")},
        {"padding on the ciphertext", replace.(3, Base.url_encode64(decode(sealed)))},
        {"a short encapsulation", replace.(1, cut.(encapsulation, 1))},
        {"a long encapsulation", replace.(1, encode(decode(encapsulation) <> <<0>>))},
        {"a short nonce", replace.(2, cut.(nonce, 1))},
        {"a long nonce", replace.(2, encode(decode(nonce) <> <<0>>))},
        {"a short ciphertext", replace.(3, cut.(sealed, 1))},
        {"a long ciphertext", replace.(3, encode(decode(sealed) <> <<0>>))},
        {"less than a tag", replace.(3, encode(<<0::120>>))},
        {"only a tag", replace.(3, encode(<<0::128>>))},
        {"base64 instead of base64url", replace.(3, "+/+/" <> binary_part(sealed, 4, 24))},
        {"stray bits in the encapsulation", replace.(1, stray_bit(encapsulation))},
        {"stray bits in the ciphertext", replace.(3, stray_bit(sealed))},
        {"empty", ""},
        {"nothing", nil},
        {"a list", [envelope]}
      ] ++
        for {part, name, count} <- [
              {1, "encapsulation", 1120},
              {2, "nonce", 12},
              {3, "ciphertext and tag", 31}
            ],
            # The first byte of each piece: ML-KEM, X25519, nonce, ciphertext, tag, and the last.
            at <- Enum.uniq([0, count - 32, count - 16, count - 1]),
            at >= 0 do
          bytes = parts |> Enum.at(part) |> decode()
          ^count = byte_size(bytes)
          {"changed byte #{at} of the #{name}", replace.(part, encode(flip(bytes, at)))}
        end

    # The stray bits are another spelling of the right bytes.
    for part <- [encapsulation, sealed], do: ^part = part |> stray_bit() |> decode() |> encode()

    for({name, key} <- keys, do: {name, {key, @context, envelope}}) ++
      for({name, context} <- contexts, do: {name, {key, context, envelope}}) ++
      for {name, envelope} <- envelopes, do: {name, {key, @context, envelope}}
  end

  # 1,120 and 31 bytes leave 4 unused bits in the last character.
  defp stray_bit(part) do
    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    size = byte_size(part) - 1
    <<start::binary-size(^size), last>> = part
    <<start::binary, Enum.at(alphabet, Enum.find_index(alphabet, &(&1 == last)) + 1)>>
  end

  defp flip(bytes, at) do
    <<before::binary-size(^at), byte, rest::binary>> = bytes
    <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>
  end

  # The format as written in the design, without the module's size limit.
  defp seal_by_hand(key, content) do
    {:ok, secret, encapsulation} = XWing.encapsulate(key.public_key)
    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, secret)
    aead_key = :crypto.mac(:hmac, :sha256, prk, "exos-seal/1\0" <> @context <> <<1>>)
    nonce = :crypto.strong_rand_bytes(12)

    {ciphertext, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, aead_key, nonce, content, @context, true)

    Enum.join(
      ["exos-seal/1" | Enum.map([encapsulation, nonce, ciphertext <> tag], &encode/1)],
      "."
    )
  end

  defp vector_key do
    <<_::binary-size(64), x25519::binary-size(32)>> =
      :crypto.hash_xof(:shake256, field("seed"), 768)

    %XWing{
      public_key: field("public_key"),
      mlkem768: field("mlkem_decapsulation_key"),
      x25519: x25519
    }
  end

  defp field(name), do: decode(@vector[name])
  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
  defp decode(part), do: Base.url_decode64!(part, padding: false)
end
