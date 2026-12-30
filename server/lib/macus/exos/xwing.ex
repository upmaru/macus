defmodule Macus.ExOS.XWing do
  @moduledoc """
  The X-Wing KEM (draft-connolly-cfrg-xwing-kem): ML-KEM-768 and X25519,
  combined with SHA3-256. The shared secret holds while either of them does.

  It uses only OTP's `:crypto`, whose ML-KEM-768 `Macus.PostQuantum` checks at
  start. `Macus.ExOS.Seal` uses it in the envelope Macus shares with exOS.

  A key pair holds the expanded ML-KEM key of 2,400 bytes, because OTP cannot
  load one from the 32-byte seed of X-Wing. Inspecting it shows no key bytes.
  An `:error` has no cause: an exception from `:crypto` can hold key material.
  """

  @mlkem_public 1184
  @mlkem_ciphertext 1088
  @label <<0x5C, 0x2E, 0x2F, 0x2F, 0x5E, 0x5C>>

  @derive {Inspect, only: []}
  @enforce_keys [:public_key, :mlkem768, :x25519]
  defstruct @enforce_keys

  @typedoc "The raw public key of 1,216 bytes and its two private parts."
  @type t :: %__MODULE__{public_key: binary(), mlkem768: binary(), x25519: binary()}

  @doc "Makes a key pair."
  @spec generate_key() :: t()
  def generate_key do
    {mlkem_public, mlkem768} = :crypto.generate_key(:mlkem768, [])
    {x25519_public, x25519} = :crypto.generate_key(:ecdh, :x25519)

    %__MODULE__{public_key: mlkem_public <> x25519_public, mlkem768: mlkem768, x25519: x25519}
  end

  @doc """
  A fresh shared secret of 32 bytes and its encapsulation of 1,120 bytes.

  Refuses a key of another size, an ML-KEM key that fails the modulus check of
  FIPS 203 and an X25519 key of low order.
  """
  @spec encapsulate(term()) :: {:ok, binary(), binary()} | :error
  def encapsulate(<<mlkem::binary-size(@mlkem_public), x25519::binary-size(32)>>) do
    {mlkem_secret, mlkem_ciphertext} = :crypto.encapsulate_key(:mlkem768, mlkem)
    {ephemeral, ephemeral_private} = :crypto.generate_key(:ecdh, :x25519)
    x25519_secret = :crypto.compute_key(:ecdh, x25519, ephemeral_private, :x25519)

    {:ok, combine(mlkem_secret, x25519_secret, ephemeral, x25519), mlkem_ciphertext <> ephemeral}
  rescue
    _ -> :error
  end

  def encapsulate(_), do: :error

  @doc """
  The shared secret of an encapsulation.

  An encapsulation for another key also gives a secret, which matches nothing
  (FIPS 203, implicit rejection). Only the envelope's tag shows the difference.
  """
  @spec decapsulate(term(), term()) :: {:ok, binary()} | :error
  def decapsulate(
        %__MODULE__{public_key: <<_::binary-size(@mlkem_public), x25519::binary-size(32)>>} = key,
        <<mlkem_ciphertext::binary-size(@mlkem_ciphertext), ephemeral::binary-size(32)>>
      ) do
    mlkem_secret = :crypto.decapsulate_key(:mlkem768, key.mlkem768, mlkem_ciphertext)
    x25519_secret = :crypto.compute_key(:ecdh, ephemeral, key.x25519, :x25519)
    {:ok, combine(mlkem_secret, x25519_secret, ephemeral, x25519)}
  rescue
    _ -> :error
  end

  def decapsulate(_, _), do: :error

  defp combine(mlkem_secret, x25519_secret, ephemeral, x25519),
    do: :crypto.hash(:sha3_256, [mlkem_secret, x25519_secret, ephemeral, x25519, @label])
end
