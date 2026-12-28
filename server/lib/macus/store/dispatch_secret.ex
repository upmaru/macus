defmodule Macus.Store.DispatchSecret do
  @moduledoc """
  The secret for the digests of request bodies that Macus remembers
  (`Macus.Store.WorkloadDispatches`).

  A body can contain a password. With a plain digest, whoever has a copy of the
  database could try values until one fits, because everything else in the body
  can be known. So the digest is an HMAC-SHA-256, and its secret is not in the
  database: it is 32 random bytes in `<state-dir>/server/dispatch-digest.key`, a
  file of the owner, mode 0600, in the owner-private gateway directory.

  A missing secret is replaced by a new one. That is safe because each digest is
  stored with the ID of its secret: one made with another secret is known to be
  undecidable, and is never taken for a changed request. A file that others can
  reach, or that is damaged, is refused and left alone.

  Neither a secret nor an error shows the bytes.
  """

  alias Macus.{Configuration, PrivatePath}

  @file_name "dispatch-digest.key"
  @bytes 32

  @derive {Inspect, only: [:id]}
  @enforce_keys [:id, :bytes]
  defstruct @enforce_keys

  @type t :: %__MODULE__{id: String.t(), bytes: binary()}

  @doc "The secret's path. Nothing is read."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state),
    do: Path.join(Configuration.gateway_dir(state), @file_name)

  @doc "Loads the secret, or creates it if there is none."
  @spec fetch(Configuration.t(), non_neg_integer()) ::
          {:ok, t()} | {:error, :missing | :unsafe | :invalid | :unwritable}
  def fetch(%Configuration{} = state, uid) do
    path = PrivatePath.system_alias(path(state))

    with :ok <- check(PrivatePath.private_dir(Configuration.gateway_dir(state), uid)) do
      case load(path, uid) do
        {:error, :missing} -> create(path, uid)
        loaded -> loaded
      end
    end
  end

  @doc "The digest under which a body is remembered."
  @spec digest(t(), binary()) :: String.t()
  def digest(%__MODULE__{bytes: bytes}, body), do: hmac(bytes, ["body\0", body])

  # Of two callers, one creates the file and both use it.
  defp create(path, uid) do
    case PrivatePath.create(path, :crypto.strong_rand_bytes(@bytes)) do
      created when created in [:ok, {:error, :exists}] -> load(path, uid)
      error -> error
    end
  end

  defp load(path, uid) do
    with :ok <- check(PrivatePath.private_entry(path, uid, :regular)),
         {:ok, %File.Stat{size: @bytes}} <- File.lstat(path),
         {:ok, <<bytes::binary-size(@bytes)>>} <- File.read(path) do
      {:ok, %__MODULE__{id: hmac(bytes, "id"), bytes: bytes}}
    else
      {:error, reason} when reason in [:missing, :unsafe] -> {:error, reason}
      _ -> {:error, :invalid}
    end
  end

  defp check(:ok), do: :ok
  defp check({:error, :enoent}), do: {:error, :missing}
  defp check({:error, :unsafe}), do: {:error, :unsafe}

  defp hmac(bytes, data),
    do: :hmac |> :crypto.mac(:sha256, bytes, data) |> Base.encode16(case: :lower)
end
