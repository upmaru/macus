defmodule Macus.ExOS.Key do
  @moduledoc """
  The gateway's ML-DSA-65 key, which signs what Macus sends to exOS.

  The private key stays on the Mac in `<state-dir>/server/exos-signing.key`: a
  PKCS#8 PEM file of the owner, mode 0600, in the owner-private gateway
  directory. exOS learns only the public key, through the appliance seed.

  `create/2` never replaces a key and `load/2` never creates one. exOS refuses
  a key its seed does not hold, so a missing key is an error to report, not one
  to repair by making another.

  The key ID is derived from the public key, so an ID can never name two keys.
  During a rotation the seed holds both (`seed_entry/1`).

  A loaded key holds a handle to the native signer. Neither it nor an error
  contains private key bytes.
  """

  alias Macus.{Configuration, PrivatePath}
  alias Teals.MLDSA65

  @file_name "exos-signing.key"
  @max_bytes 4096

  @derive {Inspect, only: [:id]}
  @enforce_keys [:id, :signer, :public_key]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: String.t(),
          signer: MLDSA65.signing_key(),
          public_key: binary()
        }

  @type reason :: :missing | :exists | :unsafe | :unwritable | :invalid | :unavailable

  @doc "The private key's path. Nothing is read."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state),
    do: Path.join(Configuration.gateway_dir(state), @file_name)

  @doc """
  Creates the key of a state that has none. The complete file appears at once,
  so neither a crash nor a second caller can leave or load a partial key.
  """
  @spec create(Configuration.t(), non_neg_integer()) :: {:ok, t()} | {:error, reason()}
  def create(%Configuration{} = state, uid) do
    with :ok <- directory(state, uid),
         {:ok, signer, der} <- MLDSA65.generate_key(),
         {:ok, key} <- key(signer),
         pem = :public_key.pem_encode([{:PrivateKeyInfo, der, :not_encrypted}]),
         :ok <- PrivatePath.create(PrivatePath.system_alias(path(state)), pem) do
      {:ok, key}
    end
  end

  @doc "Loads the key after checking that only the owner can read it."
  @spec load(Configuration.t(), non_neg_integer()) :: {:ok, t()} | {:error, reason()}
  def load(%Configuration{} = state, uid) do
    path = PrivatePath.system_alias(path(state))

    with :ok <- directory(state, uid),
         :ok <- entry(path, uid),
         {:ok, der} <- read(path),
         {:ok, signer} <- signer(der) do
      key(signer)
    end
  end

  @doc "The key's entry in the appliance seed's `gateways[].keys`: public values only."
  @spec seed_entry(t()) :: %{String.t() => String.t()}
  def seed_entry(%__MODULE__{id: id, public_key: public_key}) do
    %{"key_id" => id, "public_key" => Base.url_encode64(public_key, padding: false)}
  end

  defp key(signer) do
    with {:ok, public_key} <- MLDSA65.public_key(signer) do
      digest = :crypto.hash(:sha256, public_key) |> Base.encode16(case: :lower)
      id = "mldsa65-" <> binary_part(digest, 0, 32)
      {:ok, %__MODULE__{id: id, signer: signer, public_key: public_key}}
    end
  end

  defp directory(state, uid) do
    case PrivatePath.private_dir(Configuration.gateway_dir(state), uid) do
      :ok -> :ok
      {:error, :enoent} -> {:error, :missing}
      {:error, :unsafe} -> {:error, :unsafe}
    end
  end

  defp entry(path, uid) do
    case PrivatePath.private_entry(path, uid, :regular) do
      :ok -> :ok
      {:error, :enoent} -> {:error, :missing}
      {:error, :unsafe} -> {:error, :unsafe}
    end
  end

  defp read(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, pem} <- File.read(path),
         [{:PrivateKeyInfo, der, :not_encrypted}] <- decode(pem) do
      {:ok, der}
    else
      _ -> {:error, :invalid}
    end
  end

  # An exception from the PEM decoder could carry the file's contents.
  defp decode(pem) do
    :public_key.pem_decode(pem)
  rescue
    _ -> :error
  end

  defp signer(der) do
    case MLDSA65.load_key(der) do
      {:ok, signer} -> {:ok, signer}
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _} -> {:error, :invalid}
    end
  end
end
