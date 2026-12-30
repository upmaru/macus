defmodule Macus.ExOS.Seed do
  @moduledoc """
  The seed that tells exOS on the appliance who it is and whom it trusts.

  It names the host, its domain and target, the gateway's signing keys, and
  the reader key that exOS seals content to. Every value is public: the
  signing keys come from `Macus.ExOS.Key.seed_entry/1`, which has no private
  part, and only the fields listed here are ever written.

  `targets` lists the host ID beside the target that agents use. Requests about
  the policy and the journal are signed for the host.

  The same values always give the same bytes. The appliance compares bytes, so
  another order of the fields would restart exOS for nothing.
  """

  alias Macus.ExOS.Key

  # exOS's X-Wing public key: ML-KEM-768, then X25519.
  @reader_bytes 1216

  @derive {Inspect, only: [:sha256, :reader_key_id]}
  @enforce_keys [:bytes, :sha256, :reader_key_id]
  defstruct @enforce_keys

  @typedoc """
  `reader_key_id` is exOS's ID of the reader key: the SHA-256 of its raw
  public key. It is `nil` for a seed without one.
  """
  @type t :: %__MODULE__{
          bytes: binary(),
          sha256: String.t(),
          reader_key_id: String.t() | nil
        }

  @typedoc """
  What a seed is built from. `keys` holds two keys while one replaces the
  other. `reader` is the raw X-Wing public key, or `nil`.
  """
  @type values :: %{
          host_id: String.t(),
          domain: String.t(),
          target: String.t(),
          gateway: String.t(),
          keys: [Key.t(), ...],
          reader: binary() | nil
        }

  @doc "Builds the seed. The appliance checks the names, as exOS does."
  @spec build(values()) :: {:ok, t()} | {:error, :invalid}
  def build(
        %{host_id: host, domain: domain, target: target, gateway: gateway, keys: [_ | _] = keys} =
          values
      )
      when is_binary(host) and is_binary(domain) and is_binary(target) and is_binary(gateway) do
    with true <- Enum.all?(keys, &is_struct(&1, Key)),
         {:ok, reader, reader_key_id} <- reader(Map.get(values, :reader)),
         gateways = [object(id: gateway, keys: Enum.map(keys, &entry/1))],
         {:ok, bytes} <-
           [
             version: 1,
             host_id: host,
             domain: domain,
             targets: Enum.uniq([host, target]),
             gateways: gateways
           ]
           |> Kernel.++(reader)
           |> object()
           |> Jason.encode(escape: :unicode_safe) do
      {:ok, %__MODULE__{bytes: bytes, sha256: sha256(bytes), reader_key_id: reader_key_id}}
    else
      _ -> {:error, :invalid}
    end
  end

  def build(_), do: {:error, :invalid}

  defp entry(key), do: key |> Key.seed_entry() |> Enum.sort() |> object()

  defp reader(nil), do: {:ok, [], nil}

  defp reader(<<raw::binary-size(@reader_bytes)>>) do
    reader = object(alg: "X-Wing", public_key: Base.url_encode64(raw, padding: false))
    {:ok, [reader: reader], sha256(raw)}
  end

  defp reader(_), do: :error

  defp object(fields), do: Jason.OrderedObject.new(fields)
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
