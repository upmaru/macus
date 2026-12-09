defmodule Macus.Live.Sockets do
  @moduledoc """
  The open `/live` sockets: a unique-key `Registry` of numbered slots, at
  most `Macus.Live.max_sockets/0`. A socket process claims the first free
  slot when it starts (`claim/2`) and frees it when it exits, so the bound
  holds however many connections arrive at once. Each slot records the
  socket's id (`MacusWeb.LiveSocket.id/1`), which revocation broadcasts
  `"disconnect"` to, and the certificate it was admitted with, or `nil`,
  for `Macus.Live.Revocation`.
  """

  @registry __MODULE__

  @type certificate :: %{fingerprint: String.t(), certificate: binary()} | nil
  @type entry :: %{id: String.t(), certificate: certificate()}

  @doc false
  def child_spec(_opts),
    do: Registry.child_spec(keys: :unique, name: @registry)

  @doc """
  Claims a slot for the calling process, the socket `id` admitted with
  `certificate`. `:error` when every slot is taken or the registry is not
  running.
  """
  @spec claim(String.t(), certificate()) :: :ok | :error
  def claim(id, certificate) when is_binary(id) do
    Enum.find_value(1..Macus.Live.max_sockets(), :error, fn slot ->
      case Registry.register(@registry, slot, %{id: id, certificate: certificate}) do
        {:ok, _owner} -> :ok
        {:error, {:already_registered, _pid}} -> nil
      end
    end)
  rescue
    ArgumentError -> :error
  end

  @doc "Whether a slot is free now. A socket may still lose the race in `claim/1`."
  @spec available?() :: boolean()
  def available?, do: count() < Macus.Live.max_sockets()

  @doc "The number of open sockets."
  @spec count() :: non_neg_integer()
  def count, do: Registry.count(@registry)

  @doc "`{pid, %{id: id, certificate: certificate}}` for every open socket."
  @spec entries() :: [{pid(), entry()}]
  def entries do
    Registry.select(@registry, [{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
  rescue
    ArgumentError -> []
  end
end
