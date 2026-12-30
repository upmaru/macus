defmodule Macus.ExOS.Seal do
  @moduledoc """
  The envelope `exos-seal/1`, which exOS defines:

      exos-seal/1.<encapsulation>.<nonce>.<ciphertext and tag>

  Each part is base64url without padding. The key for AES-256-GCM comes from
  the X-Wing secret with HKDF-SHA-256, no salt and the info
  `"exos-seal/1" <> <<0>> <> context`. The context is also the associated data,
  so an envelope opens only for the record it was made for.

  Macus opens what exOS sealed to its reader key, and seals provider keys to
  exOS. Neither an error nor an exception of this module has a key, content, an
  envelope or the cause of a failure in it.
  """

  alias Macus.ExOS.XWing

  @version "exos-seal/1"
  @max_content 4_194_304
  # The lengths of base64url without padding: 1,120 and 12 bytes, and the
  # content with its tag of 16 bytes.
  @encapsulation 1494
  @nonce 16
  @min_sealed 22
  @max_sealed div(4 * (@max_content + 16) + 2, 3)

  @doc """
  Seals up to 4 MiB to the raw X-Wing public key of a recipient.

  A key of any other kind is refused. There is no classical seal.
  """
  @spec seal(term(), binary(), binary()) ::
          {:ok, String.t()} | {:error, :recipient_not_post_quantum}
  def seal(public_key, context, content)
      when is_binary(context) and is_binary(content) and byte_size(content) <= @max_content do
    case XWing.encapsulate(public_key) do
      {:ok, secret, encapsulation} ->
        nonce = :crypto.strong_rand_bytes(12)
        key = derive(secret, context)

        {ciphertext, tag} =
          :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, content, context, 16, true)

        parts = for part <- [encapsulation, nonce, ciphertext <> tag], do: encode(part)
        {:ok, Enum.join([@version | parts], ".")}

      :error ->
        {:error, :recipient_not_post_quantum}
    end
  end

  # Without this clause the exception would carry the content.
  def seal(_, _, _),
    do: raise(ArgumentError, "the context and the content must be binaries, of up to 4 MiB")

  @doc """
  Opens an envelope with the private key and the context of its record.

  Every failure is the same `:content_unreadable`. The size of each part is
  checked before anything is decoded.
  """
  @spec open(term(), term(), term()) :: {:ok, binary()} | {:error, :content_unreadable}
  def open(
        %XWing{} = private_key,
        context,
        <<@version, ".", encapsulation::binary-size(@encapsulation), ".",
          nonce::binary-size(@nonce), ".", sealed::binary>>
      )
      when is_binary(context) and byte_size(sealed) in @min_sealed..@max_sealed do
    with {:ok, encapsulation} <- decode(encapsulation),
         {:ok, nonce} <- decode(nonce),
         {:ok, sealed} <- decode(sealed),
         {:ok, secret} <- XWing.decapsulate(private_key, encapsulation),
         content when is_binary(content) <-
           decrypt(derive(secret, context), nonce, sealed, context) do
      {:ok, content}
    else
      _ -> {:error, :content_unreadable}
    end
  end

  def open(_, _, _), do: {:error, :content_unreadable}

  defp decrypt(key, nonce, sealed, context) do
    size = byte_size(sealed) - 16
    <<ciphertext::binary-size(^size), tag::binary-size(16)>> = sealed
    :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, ciphertext, context, tag, false)
  end

  # HKDF-SHA-256 (RFC 5869). One block of its output is the key of 32 bytes.
  defp derive(secret, context) do
    prk = :crypto.mac(:hmac, :sha256, <<0::256>>, secret)
    :crypto.mac(:hmac, :sha256, prk, [@version, 0, context, 1])
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)

  # Elixir also accepts padding and stray bits at the end. The format has one
  # spelling for the same bytes.
  defp decode(part) do
    with {:ok, bytes} <- Base.url_decode64(part, padding: false),
         ^part <- encode(bytes),
         do: {:ok, bytes}
  end
end
