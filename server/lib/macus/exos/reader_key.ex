defmodule Macus.ExOS.ReaderKey do
  @moduledoc """
  The private X-Wing keys to which exOS seals its journal (design decision 14 of
  `route-workloads-through-exos`).

  Each is one JSON file of the owner, mode 0600, in
  `<state-dir>/server/exos-reader`, mode 0700. Its name is the key ID of exOS:
  the lowercase hex SHA-256 of the raw public key. It holds the expanded ML-KEM
  key, which is the form that OTP makes and can load.

  `create/2` never replaces a key and `load/3` never creates one. Whatever exOS
  sealed to a lost key can never be opened again, so a missing key is an error
  to report, not one to repair by making another. Nothing here deletes a key.

  A key is loaded only if its file is exactly what `create/2` would write for
  it, so another field, spelling or length is refused, and if a secret for its
  public key comes back through both private parts.

  An error names no cause beyond its atom. Neither it nor an inspected key shows
  a byte of the file.
  """

  alias Macus.{Configuration, PrivatePath}
  alias Macus.ExOS.XWing

  @directory "exos-reader"
  @max_bytes 8192
  @version 1
  @alg "X-Wing"
  @fields ~w(alg mlkem768 public_key version x25519)

  @derive {Inspect, only: [:id]}
  @enforce_keys [:id, :pair]
  defstruct @enforce_keys

  @typedoc "`pair` is for `Macus.ExOS.Seal.open/3`."
  @type t :: %__MODULE__{id: String.t(), pair: XWing.t()}

  @type reason :: :missing | :unsafe | :invalid | :unwritable

  @doc "The file of the key `id`. Nothing is read."
  @spec path(Configuration.t(), String.t()) :: String.t()
  def path(%Configuration{} = state, id), do: Path.join(directory(state), id <> ".key")

  @doc """
  Makes a key and returns it as `load/3` reads it back from the disk. The
  complete file appears at once, so a stop leaves a whole key or none.
  """
  @spec create(Configuration.t(), non_neg_integer()) :: {:ok, t()} | {:error, reason()}
  def create(%Configuration{} = state, uid) do
    pair = XWing.generate_key()
    id = id(pair.public_key)

    with :ok <- ensure_directory(state, uid),
         :ok <- write(PrivatePath.system_alias(path(state, id)), encode(pair)) do
      load(state, uid, id)
    end
  end

  @doc "Loads the key `id` after checking that only the owner can read it."
  @spec load(Configuration.t(), non_neg_integer(), String.t()) :: {:ok, t()} | {:error, reason()}
  def load(%Configuration{} = state, uid, id) do
    with true <- id?(id) || {:error, :invalid},
         path = PrivatePath.system_alias(path(state, id)),
         :ok <- check(PrivatePath.private_dir(directory(state), uid)),
         :ok <- check(PrivatePath.private_entry(path, uid, :regular)),
         {:ok, bytes} <- read(path),
         {:ok, pair} <- decode(bytes),
         true <- (id(pair.public_key) == id and works?(pair)) || {:error, :invalid} do
      {:ok, %__MODULE__{id: id, pair: pair}}
    end
  end

  @doc """
  The IDs of all key files, sorted. They are not opened. A state without the
  directory has none.
  """
  @spec list(Configuration.t(), non_neg_integer()) :: {:ok, [String.t()]} | {:error, :unsafe}
  def list(%Configuration{} = state, uid) do
    directory = PrivatePath.system_alias(directory(state))

    with :ok <- PrivatePath.private_dir(directory, uid),
         {:ok, names} <- File.ls(directory) do
      ids = for name <- names, id = Path.basename(name, ".key"), id <> ".key" == name, do: id
      {:ok, ids |> Enum.filter(&id?/1) |> Enum.sort()}
    else
      {:error, :enoent} -> {:ok, []}
      _ -> {:error, :unsafe}
    end
  end

  @doc "The ID that exOS gives a raw public key."
  @spec id(binary()) :: String.t()
  def id(public_key), do: :sha256 |> :crypto.hash(public_key) |> Base.encode16(case: :lower)

  defp id?(id), do: is_binary(id) and id =~ ~r/\A[0-9a-f]{64}\z/

  defp directory(state), do: Path.join(Configuration.gateway_dir(state), @directory)

  # The gateway directory must be there and private: serving has checked it.
  defp ensure_directory(state, uid) do
    directory = PrivatePath.system_alias(directory(state))

    with :ok <- check(PrivatePath.private_dir(Configuration.gateway_dir(state), uid)),
         {:error, :enoent} <- PrivatePath.private_dir(directory, uid),
         :ok <- make(directory) do
      check(PrivatePath.private_dir(directory, uid))
    end
  end

  # Private before it has its name. A stop between two steps then never leaves a
  # directory that every later start would refuse, and no other caller sees one.
  defp make(directory) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    temporary = Path.join(Path.dirname(directory), ".#{@directory}.#{suffix}.tmp")

    with :ok <- File.mkdir(temporary),
         :ok <- File.chmod(temporary, 0o700),
         :ok <- File.rename(temporary, directory) do
      :ok
    else
      {:error, reason} ->
        File.rmdir(temporary)
        # Another caller was faster and has a key in it. The check after this one decides.
        if reason in [:eexist, :enotempty], do: :ok, else: {:error, :unwritable}
    end
  end

  # The name is the digest of the key, so an entry that exists is not this key's.
  defp write(path, bytes) do
    with {:error, _} <- PrivatePath.create(path, bytes), do: {:error, :unwritable}
  end

  defp read(path) do
    with {:ok, %File.Stat{size: size}} when size <= @max_bytes <- File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      {:ok, bytes}
    else
      _ -> {:error, :invalid}
    end
  end

  defp encode(pair) do
    fields = %{
      "alg" => @alg,
      "mlkem768" => encode64(pair.mlkem768),
      "public_key" => encode64(pair.public_key),
      "version" => @version,
      "x25519" => encode64(pair.x25519)
    }

    Jason.encode!(Jason.OrderedObject.new(Enum.map(@fields, &{&1, fields[&1]})))
  end

  # Equal to its own encoding: exactly these fields, once, each in one spelling.
  defp decode(bytes) do
    with {:ok, %{"public_key" => public, "mlkem768" => mlkem, "x25519" => x25519}} <-
           Jason.decode(bytes),
         {:ok, <<public::binary-size(1216)>>} <- decode64(public),
         {:ok, <<mlkem::binary-size(2400)>>} <- decode64(mlkem),
         {:ok, <<x25519::binary-size(32)>>} <- decode64(x25519),
         pair = %XWing{public_key: public, mlkem768: mlkem, x25519: x25519},
         true <- encode(pair) == bytes do
      {:ok, pair}
    else
      _ -> {:error, :invalid}
    end
  end

  defp works?(pair) do
    with {:ok, secret, encapsulation} <- XWing.encapsulate(pair.public_key),
         {:ok, opened} <- XWing.decapsulate(pair, encapsulation) do
      secret == opened
    else
      _ -> false
    end
  end

  defp encode64(bytes), do: Base.url_encode64(bytes, padding: false)
  defp decode64(text) when is_binary(text), do: Base.url_decode64(text, padding: false)
  defp decode64(_), do: :error

  defp check(:ok), do: :ok
  defp check({:error, :enoent}), do: {:error, :missing}
  defp check({:error, :unsafe}), do: {:error, :unsafe}
end
