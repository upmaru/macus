defmodule Macus.Store.ExOSIdentity do
  @moduledoc """
  What the store knows of this installation as an exOS host: its host ID
  (`Macus.Store.ExOSHost`) and its reader keys (`Macus.Store.ExOSReaderKey`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Each change is one write transaction that looks at the
  records first. The store runs one at a time, also for two servers, so of two
  callers the later one finds what the earlier one wrote.
  """

  alias Macus.Repo
  alias Macus.Store.{Actor, ExOSHost, ExOSReaderKey, Governed}

  @host_id ~r/\Amacus-[0-9a-f]{32}\z/

  @doc "Whether `id` has the form of a host ID that Macus makes."
  @spec host_id?(term()) :: boolean()
  def host_id?(id), do: is_binary(id) and Regex.match?(@host_id, id)

  @doc "The host ID's record, or nil."
  @spec host() :: ExOSHost.t() | nil
  def host, do: Repo.get_by(ExOSHost, key: "host")

  @doc "Makes the host ID. If there is one already, that one is returned."
  @spec make_host!() :: ExOSHost.t()
  def make_host!,
    do: choose!("macus-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower), "make")

  @doc "Takes the host ID that the data disk has, if this store has none."
  @spec adopt_host!(String.t()) :: ExOSHost.t()
  def adopt_host!(id), do: choose!(id, "adopt")

  defp choose!(id, event) do
    transaction!(fn ->
      host() || created!(ExOSHost.Event, Repo.insert!(%ExOSHost{host_id: id}), system(), event)
    end)
  end

  @doc "The appliance names this host, or has a data disk without one. Returns the record."
  @spec move_host!(String.t()) :: ExOSHost.t()
  def move_host!(event) when event in ["install", "new_disk"] do
    transaction!(fn ->
      case {host(), event} do
        {%{current_state: "chosen"} = host, "install"} -> move!(host, system(), event)
        {%{current_state: "installed"} = host, "new_disk"} -> move!(host, system(), event)
        {host, _event} -> host
      end
    end)
  end

  @doc "The key with the ID `id`, or nil."
  @spec reader_key(String.t()) :: ExOSReaderKey.t() | nil
  def reader_key(id), do: Repo.get_by(ExOSReaderKey, key_id: id)

  @doc "The ID of the key in `state`, `new` or `current`, or nil."
  @spec reader_key_in(String.t()) :: String.t() | nil
  def reader_key_in(state) when state in ["new", "current"] do
    with %{key_id: id} <- key_in(state), do: id
  end

  @doc "Whether there is a record of any key."
  @spec reader_keys?() :: boolean()
  def reader_keys?, do: Repo.exists?(ExOSReaderKey)

  @doc "Records the first key. If there is a record of any, nothing is changed."
  @spec first_reader_key!(String.t()) :: :ok
  def first_reader_key!(id) do
    transaction!(fn ->
      unless reader_keys?(), do: add!(id, system(), "make")
      :ok
    end)
  end

  @doc """
  Records that exOS has the key `id`. It is current now, and the one before it
  retired. A key that is not known here is recorded too, unless another one
  waits to take its place. A retired one stays retired.
  """
  @spec reported_reader_key!(String.t()) :: :ok
  def reported_reader_key!(id) do
    transaction!(fn ->
      if is_nil(reader_key(id)) and is_nil(key_in("new")), do: add!(id, system(), "report")

      with %{current_state: "new"} = key <- reader_key(id) do
        current = key_in("current")
        if current, do: move!(current, system(), "retire")
        move!(key, system(), "activate")
      end

      :ok
    end)
  end

  @doc """
  Records the owner's next key `id`. `lost` is the ID of a waiting key whose
  file is gone, which it replaces, or nil. Returns the ID of the key that waits
  now, which is another one if another command was faster.
  """
  @spec replace_reader_key!(Actor.t(), String.t(), String.t() | nil) :: String.t()
  def replace_reader_key!(%Actor{} = owner, id, lost) do
    transaction!(fn ->
      case key_in("new") do
        %{key_id: waiting} when waiting != lost ->
          waiting

        waiting ->
          if waiting, do: move!(waiting, owner, "discard")
          add!(id, owner, "replace")
          id
      end
    end)
  end

  defp key_in(state), do: Repo.get_by(ExOSReaderKey, current_state: state)

  defp add!(id, actor, event),
    do: created!(ExOSReaderKey.Event, Repo.insert!(%ExOSReaderKey{key_id: id}), actor, event)

  defp created!(schema, record, actor, event) do
    {:ok, _} = Governed.created(schema, record, actor, event)
    record
  end

  defp move!(record, actor, event) do
    {:ok, record} = Governed.transition(record, actor, event)
    record
  end

  defp system, do: Actor.system()

  defp transaction!(fun) do
    {:ok, result} = Repo.transaction(fun)
    result
  end
end
