defmodule Macus.ExOS.Identity do
  @moduledoc """
  Who this installation is for exOS, and the keys that go with it (design
  decisions 3 and 14 of `route-workloads-through-exos`).

  The host ID is generated once and kept in the store
  (`Macus.Store.ExOSIdentity`). The target, the gateway and the domain have the
  same fixed names on every Mac. None of them says anything about the Mac or its
  owner.

  ## Whose data disk it is

  exOS's policy and journal are on the data disk and belong to one host ID. exOS
  ends its policy for good when its seed names another one. So Macus compares
  with the disk before it sends a seed (`compare/3`). Health names the disk's
  host in `exos_seed` as `host_id`, `null` for a disk without one.

  | Store | Data disk | |
  | --- | --- | --- |
  | none | none | makes the ID |
  | none | an ID | adopts it: this is the same host with a new store |
  | an ID | the same | goes on |
  | an ID | none | keeps the ID and sends it to the new disk |
  | an ID | another | `other_host`: sends nothing until the owner acts |

  An appliance that does not report `host_id` cannot tell whether its disk has a
  host. Macus makes and sends nothing then.

  The comparison does not depend on a key. The list of agent projects needs only
  it and the values of `signer/2`, so the owner can still take a project away
  while the reader key is lost.

  ## The reader key

  Macus makes one by itself only if neither its store nor the appliance has one
  and the disk has no host. The file is written, loaded and tried before there
  is a record, and the record is written before the seed is sent. A stop in
  between leaves a file that the next start uses.

  A key that only the appliance names becomes the current one, whether its file
  is here or not, because exOS seals to it. Without the file it is missing, like
  one whose file was deleted. `readable/2` says so before each search and
  submission of an agent (`Macus.ExOS.Agent`), and only `replace/3` makes
  another.
  """

  alias Macus.{Configuration, Store}
  alias Macus.ExOS.{Key, ReaderKey, SeedDelivery}
  alias Macus.Store.{Actor, ExOSIdentity}

  @target "local"
  @gateway "macus"
  @domain "macus.internal"
  @key_id ~r/\A[0-9a-f]{64}\z/

  @typedoc "What keeps Macus from sending the seed."
  @type problem ::
          :host_unreported
          | :host_unknown
          | :other_host
          | {:signing_key, Key.reason()}
          | {:reader_key, ReaderKey.reason()}
          | :store_unavailable

  @doc "`compare/3` for the served state, as `Macus.ExOS.SeedDelivery` calls it."
  @spec compare(map()) :: :ok | {:error, problem()}
  def compare(installed) do
    with {:ok, state, uid} <- owner(), do: compare(state, uid, installed)
  end

  @doc """
  Compares the host with the data disk of `installed`, the `exos_seed` of
  runtime health, and makes or adopts the ID if that is safe. `:ok` means that
  what is signed for this host may be sent. No key is read.
  """
  @spec compare(Configuration.t(), non_neg_integer(), map()) :: :ok | {:error, problem()}
  def compare(state, _uid, %{} = installed) do
    Store.run(state, fn ->
      with {:ok, _host} <- host(ExOSIdentity.host(), installed), do: :ok
    end)
  end

  @doc "`settle/3` for the served state, as `Macus.ExOS.SeedDelivery` calls it."
  @spec settle(map()) :: :ok | {:error, problem()}
  def settle(installed) do
    with {:ok, state, uid} <- owner(), do: settle(state, uid, installed)
  end

  @doc """
  Compares with `installed` like `compare/3`, and also makes the keys that are
  missing if that is safe. `:ok` means that `seed/2` may be sent. Calling it
  again changes nothing more.
  """
  @spec settle(Configuration.t(), non_neg_integer(), map()) :: :ok | {:error, problem()}
  def settle(state, uid, %{} = installed) do
    Store.run(state, fn ->
      with {:ok, host} <- host(ExOSIdentity.host(), installed),
           :ok <- signing_key(state, uid, host),
           :ok <- reader_key(state, uid, installed) do
        if installed["host_id"] == host.host_id, do: ExOSIdentity.move_host!("install")
        :ok
      end
    end)
  end

  defp host(host, %{"host_id" => id} = installed) do
    case {host, id} do
      {nil, nil} ->
        # Another state means a seed that Macus did not send.
        if installed["state"] == "absent",
          do: {:ok, ExOSIdentity.make_host!()},
          else: {:error, :host_unknown}

      {nil, id} ->
        if ExOSIdentity.host_id?(id),
          do: same(ExOSIdentity.adopt_host!(id), id),
          else: {:error, :host_unknown}

      {_host, nil} ->
        {:ok, ExOSIdentity.move_host!("new_disk")}

      {host, id} ->
        same(host, id)
    end
  end

  defp host(_host, _installed), do: {:error, :host_unreported}

  defp same(%{host_id: id} = host, id), do: {:ok, host}
  defp same(_host, _id), do: {:error, :other_host}

  # Until the disk has named this host, nobody relies on an earlier key.
  defp signing_key(state, uid, host) do
    case Key.load(state, uid) do
      {:ok, _key} -> :ok
      {:error, :missing} when host.current_state == "chosen" -> make_signing_key(state, uid)
      {:error, reason} -> {:error, {:signing_key, reason}}
    end
  end

  defp make_signing_key(state, uid) do
    case Key.create(state, uid) do
      {:ok, _key} -> :ok
      # Another server was faster.
      {:error, :exists} -> :ok
      {:error, reason} -> {:error, {:signing_key, reason}}
    end
  end

  defp reader_key(state, uid, installed) do
    reported = installed["reader_key_id"]

    made =
      cond do
        is_binary(reported) and Regex.match?(@key_id, reported) ->
          ExOSIdentity.reported_reader_key!(reported)

        ExOSIdentity.reader_keys?() ->
          :ok

        true ->
          first(state, uid, installed["host_id"] == nil)
      end

    with :ok <- made, {:ok, _key} <- sent(state, uid), do: :ok
  end

  # A file without any record is from a stop before the record, or its store is
  # gone. Both times it is a key of this Mac.
  defp first(state, uid, new_disk?) do
    with {:ok, ids} <- ReaderKey.list(state, uid) do
      found = Enum.find(ids, &match?({:ok, _}, ReaderKey.load(state, uid, &1)))

      cond do
        found -> ExOSIdentity.first_reader_key!(found)
        new_disk? -> with {:ok, id} <- create(state, uid), do: ExOSIdentity.first_reader_key!(id)
        true -> {:error, {:reader_key, :missing}}
      end
    else
      {:error, reason} -> {:error, {:reader_key, reason}}
    end
  end

  defp create(state, uid) do
    case ReaderKey.create(state, uid) do
      {:ok, key} -> {:ok, key.id}
      {:error, reason} -> {:error, {:reader_key, reason}}
    end
  end

  # The key that the seed names: the next one, if one waits.
  defp sent(state, uid),
    do:
      load(state, uid, ExOSIdentity.reader_key_in("new") || ExOSIdentity.reader_key_in("current"))

  defp load(_state, _uid, nil), do: {:error, {:reader_key, :missing}}

  defp load(state, uid, id) do
    with {:error, reason} <- ReaderKey.load(state, uid, id), do: {:error, {:reader_key, reason}}
  end

  @doc "`seed/2` for the served state."
  @spec seed() :: {:ok, map()} | {:error, problem()}
  def seed do
    with {:ok, state, uid} <- owner(), do: seed(state, uid)
  end

  @doc "The values for `Macus.ExOS.Seed.build/1`, all of them public. Makes nothing."
  @spec seed(Configuration.t(), non_neg_integer()) :: {:ok, map()} | {:error, problem()}
  def seed(state, uid) do
    Store.run(state, fn ->
      with %{host_id: host_id} <- ExOSIdentity.host() || {:error, :host_unknown},
           {:ok, reader} <- sent(state, uid),
           {:signing_key, {:ok, key}} <- {:signing_key, Key.load(state, uid)} do
        {:ok,
         %{
           host_id: host_id,
           domain: @domain,
           target: @target,
           gateway: @gateway,
           keys: [key],
           reader: reader.pair.public_key
         }}
      else
        {:signing_key, {:error, reason}} -> {:error, {:signing_key, reason}}
        error -> error
      end
    end)
  end

  @doc "`signer/2` for the served state."
  @spec signer() :: {:ok, map()} | {:error, problem()}
  def signer do
    with {:ok, state, uid} <- owner(), do: signer(state, uid)
  end

  @doc """
  What `Macus.Incus.Access.Delivery` needs to sign a list: the host, the gateway
  and the signing key, as `seed/2` names them. Does not need the reader key.
  """
  @spec signer(Configuration.t(), non_neg_integer()) :: {:ok, map()} | {:error, problem()}
  def signer(state, uid) do
    Store.run(state, fn ->
      with %{host_id: host_id} <- ExOSIdentity.host() || {:error, :host_unknown},
           {:signing_key, {:ok, key}} <- {:signing_key, Key.load(state, uid)} do
        {:ok, %{host_id: host_id, gateway: @gateway, keys: [key]}}
      else
        {:signing_key, {:error, reason}} -> {:error, {:signing_key, reason}}
        error -> error
      end
    end)
  end

  @doc """
  The host, the target and the gateway, as `seed/2` names them. Needs no key.
  """
  @spec names(Configuration.t()) ::
          {:ok, Macus.ExOS.Baseline.host()} | {:error, problem()}
  def names(state) do
    Store.run(state, fn ->
      case ExOSIdentity.host() do
        %{host_id: host_id} -> {:ok, %{host: host_id, target: @target, gateway: @gateway}}
        nil -> {:error, :host_unknown}
      end
    end)
  end

  @doc """
  Whether Macus can read what exOS records now. exOS may already have a key that
  waits here, so that one counts too. A state without a host ID has no exOS of
  its own, and there is nothing to read.
  """
  @spec readable(Configuration.t(), non_neg_integer()) :: :ok | {:error, problem()}
  def readable(state, uid) do
    Store.run(state, fn -> if ExOSIdentity.host(), do: in_use(state, uid), else: :ok end)
  end

  defp in_use(state, uid) do
    case Enum.filter(["current", "new"] |> Enum.map(&ExOSIdentity.reader_key_in/1), & &1) do
      [] ->
        {:error, {:reader_key, :missing}}

      ids ->
        Enum.find_value(ids, :ok, fn id ->
          with {:ok, _key} <- load(state, uid, id), do: nil
        end)
    end
  end

  @doc "What the owner is shown: the host ID, the reader keys and what is wrong."
  @spec status(Configuration.t(), non_neg_integer()) ::
          %{
            host_id: String.t() | nil,
            reader_key: String.t() | nil,
            next_reader_key: String.t() | nil,
            problem: problem() | nil
          }
          | {:error, :store_unavailable}
  def status(state, uid) do
    Store.run(state, fn ->
      host = ExOSIdentity.host()

      problem =
        case {SeedDelivery.problem(state), readable(state, uid)} do
          # The key may have come back or gone since the appliance was asked.
          {{:reader_key, _}, :ok} -> nil
          {problem, :ok} -> problem
          {nil, {:error, reason}} -> reason
          # No first key could be made, so none is lost.
          {{:reader_key, :unwritable} = problem, _} -> problem
          {{:reader_key, _}, {:error, reason}} -> reason
          {problem, _} -> problem
        end

      %{
        host_id: host && host.host_id,
        reader_key: ExOSIdentity.reader_key_in("current"),
        next_reader_key: ExOSIdentity.reader_key_in("new"),
        problem: problem
      }
    end)
  end

  @doc """
  Makes the next reader key for the owner of `uid` and has it sent. Returns its
  ID. It is current once the appliance reports it, and the earlier one is kept
  as retired. While one waits already, that one is sent and no other is made.

  Options, both `false`: `:confirmed`, that exOS may restart, and `:lose`, that
  what was sealed to a missing or invalid key stays closed for ever.
  """
  @spec replace(Configuration.t(), non_neg_integer(), keyword()) ::
          {:ok, String.t()}
          | {:error, :no_reader_key | :replacement_not_confirmed | {:sealed_content, term()}}
          | {:error, problem() | :no_owner_actor}
  def replace(state, uid, opts) do
    confirmed? = opts[:confirmed] == true
    lose? = opts[:lose] == true

    result =
      Store.run(state, fn ->
        with true <- ExOSIdentity.host() != nil || {:error, :no_reader_key},
             %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
             waiting = ExOSIdentity.reader_key_in("new"),
             usable? = waiting != nil and match?({:ok, _}, load(state, uid, waiting)),
             :ok <- if(usable?, do: :ok, else: losing(in_use(state, uid), lose?)),
             true <- confirmed? || {:error, :replacement_not_confirmed} do
          if usable?, do: {:ok, waiting}, else: next(state, uid, owner, waiting)
        end
      end)

    if match?({:ok, _}, result), do: SeedDelivery.kick(state)
    result
  end

  defp losing(:ok, _lose?), do: :ok

  # The file may be the right one, so its permissions are for the owner to repair.
  defp losing({:error, {:reader_key, :unsafe}} = error, _lose?), do: error
  defp losing({:error, {:reader_key, _reason}}, true), do: :ok
  defp losing({:error, {:reader_key, reason}}, false), do: {:error, {:sealed_content, reason}}

  defp next(state, uid, owner, lost) do
    with {:ok, id} <- create(state, uid),
         do: {:ok, ExOSIdentity.replace_reader_key!(owner, id, lost)}
  end

  @doc "The code and the text of a problem, for the owner."
  @spec describe(problem()) :: {String.t(), String.t()}
  def describe(:host_unreported),
    do: {"host_unreported", "The appliance does not say whether its data disk has an exOS host."}

  def describe(:host_unknown),
    do:
      {"host_unknown",
       "The appliance has exOS data of a host that Macus does not know. Macus sends exOS nothing and changes nothing."}

  def describe(:other_host),
    do:
      {"other_host",
       "The data disk belongs to another Macus installation. Macus sends exOS nothing and changes nothing, and agents cannot use exOS. Bring back the state directory or the data disk that belongs to the other."}

  def describe({:signing_key, reason}),
    do:
      {"signing_key_#{reason}",
       "The key with which Macus signs its requests to exOS is #{word(reason)} (server/exos-signing.key). Agents cannot use exOS."}

  def describe({:reader_key, reason}) when reason in [:missing, :invalid],
    do:
      {"reader_key_#{reason}",
       "The key with which Macus reads what exOS records is #{word(reason)} (server/exos-reader). Without it, what agents sent, the plans and the results can never be opened again. Who asked for what and how it ended stays readable, and instances are not affected. Agents cannot use exOS until you bring the file back or replace the key."}

  def describe({:reader_key, reason}),
    do:
      {"reader_key_#{reason}",
       "The key with which Macus reads what exOS records is #{word(reason)} (server/exos-reader). Agents cannot use exOS until this is repaired."}

  def describe(:store_unavailable),
    do: {"store_unavailable", "The server store (server/macus.db) is unavailable."}

  defp word(:missing), do: "missing"
  defp word(:invalid), do: "damaged"
  defp word(:unsafe), do: "open to other users, or a link"
  defp word(:unwritable), do: "not writable"
  defp word(_reason), do: "unavailable"

  defp owner do
    with :error <- Macus.Auth.owner(), do: {:error, :store_unavailable}
  end
end
