defmodule Macus.PostQuantum do
  @moduledoc """
  The post-quantum algorithms the server needs from the runtime's `:crypto`:
  ML-KEM-768 and ML-DSA-65. Erlang/OTP 28 has both when it is linked with
  OpenSSL 3.5 or later.

  `Macus.Application` checks them before anything else, so a server on a
  runtime without them stops before it reads or changes its state.
  `Macus.Release` checks them when it records a release.
  """

  @required [kems: :mlkem768, public_keys: :mldsa65]

  @type reason :: {:crypto_not_post_quantum, [atom(), ...]}

  @doc """
  `:ok`, or the missing algorithms. `supports` answers as
  `:crypto.supports/1`, which raises for a kind the runtime does not know.
  """
  @spec check((atom() -> [atom()])) :: :ok | {:error, reason()}
  def check(supports \\ &:crypto.supports/1) do
    case for {kind, name} <- @required, name not in supported(supports, kind), do: name do
      [] -> :ok
      missing -> {:error, {:crypto_not_post_quantum, missing}}
    end
  end

  defp supported(supports, kind) do
    supports.(kind)
  rescue
    _ -> []
  end

  @doc "The OpenSSL version `:crypto` runs with, such as `\"OpenSSL 3.5.8 25 Aug 2026\"`."
  @spec openssl() :: String.t()
  def openssl do
    [{_name, _number, version} | _] = :crypto.info_lib()
    to_string(version)
  end

  @doc "A message for the owner."
  @spec describe(reason()) :: String.t()
  def describe({:crypto_not_post_quantum, missing}) do
    "crypto_not_post_quantum: the Erlang runtime's crypto (#{openssl()}) lacks " <>
      Enum.join(missing, " and ") <>
      ". Macus needs Erlang/OTP 28 with OpenSSL 3.5 or later; nothing was changed"
  end
end
