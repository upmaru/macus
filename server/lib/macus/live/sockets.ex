defmodule Macus.Live.Sockets do
  @moduledoc """
  The open `/live` sockets: a unique-key `Registry` of numbered slots, at
  most `Macus.Live.max_sockets/0`. A socket process claims the first free
  slot when it starts (`claim/1`) and frees it when it exits, so the bound
  holds however many connections arrive at once. Each slot records the
  certificate the socket was admitted with, or `nil`, for
  `Macus.Live.Revocation`.
  """

  @registry __MODULE__

  @type certificate :: %{fingerprint: String.t(), certificate: binary()} | nil

  @doc false
  def child_spec(_opts),
    do: Registry.child_spec(keys: :unique, name: @registry)

  @doc """
  Claims a slot for the calling process, admitted with `certificate`.
  `:error` when every slot is taken or the registry is not running.
  """
  @spec claim(certificate()) :: :ok | :error
  def claim(certificate) do
    Enum.find_value(1..Macus.Live.max_sockets(), :error, fn slot ->
      case Registry.register(@registry, slot, %{certificate: certificate}) do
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

  @doc "`{pid, %{certificate: certificate}}` for every open socket."
  @spec entries() :: [{pid(), %{certificate: certificate()}}]
  def entries do
    Registry.select(@registry, [{{:_, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}])
  rescue
    ArgumentError -> []
  end
end
