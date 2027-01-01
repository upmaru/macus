defmodule Macus.Live do
  @moduledoc """
  The read-only live channel at `/live` (`MacusWeb.LiveSocket`): one
  Phoenix socket per client that multiplexes topics, each fed by one
  observer of its source and fanned out over `Macus.PubSub`.

  A socket is admitted with a bearer credential, a client certificate that
  gateway trust grants the `incus` scope, or both, and topics authorize
  again on join. Both credentials stay tied to the socket for its life:

    * a bearer credential is registered with `Macus.Auth.Streams`, which
      closes the socket when the credential is revoked or expires;
    * every socket holds a slot in `Macus.Live.Sockets`, which bounds their
      number and records the certificate it was admitted with, and
      `Macus.Live.Revocation` closes a socket whose certificate gateway
      trust no longer grants the `incus` scope.

  Either closes the socket within the gateway's 5 s revocation bound. The
  channel changes nothing: clients can join, leave and heartbeat, and
  nothing else.

  Configuration: `config :macus, Macus.Live, max_sockets: 32`.
  """

  @max_sockets 32

  alias Macus.Live.{Observers, Subscription}

  @doc """
  The socket registry, the revocation sweeper, the live access records, the
  observers and their read tasks.
  """
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    [Macus.Live.Sockets, Macus.Live.Revocation, Macus.Live.AccessLog] ++
      Observers.child_specs() ++ [{Task.Supervisor, name: Macus.Live.Tasks}]
  end

  @doc "The `Macus.PubSub` topic an observer of `key` from `source` broadcasts on."
  @spec pubsub_topic(module(), term()) :: String.t()
  def pubsub_topic(source, key), do: "live:" <> source.topic(key)

  @doc """
  Subscribes the calling process to `key` from `source`
  (`Macus.Live.Source`), starting its observer if none runs. Returns the
  subscription with the observer's current entry: `:pending`, `{:value,
  value}` or `{:unavailable, reason}`. Broadcasts then arrive as messages
  for `Macus.Live.Subscription.accept/2`, and the observer's exit as a
  `DOWN` for `Macus.Live.Subscription.down?/2`.

  `opts` reach the source's `init/2` when this call starts the observer,
  and may set `:grace`, `:backoff` and `:max_backoff` in milliseconds.
  `:subscriber` names who subscribes in the observer's log (for a channel,
  the certificate that joined), and `:limit` bounds the observers of
  `source` (`Macus.Live.Observers.ensure/3`).

  A process holds at most one subscription to a topic: the PubSub
  subscription and the observer's record of the subscriber are per
  process, so ending one would end both.
  """
  @spec subscribe(module(), term(), keyword()) :: {:ok, Subscription.t()} | {:error, term()}
  def subscribe(source, key, opts \\ []) do
    topic = pubsub_topic(source, key)
    :ok = Phoenix.PubSub.subscribe(Macus.PubSub, topic)

    case attach(source, key, opts) do
      {:ok, subscription} ->
        {:ok, subscription}

      {:error, reason} ->
        Phoenix.PubSub.unsubscribe(Macus.PubSub, topic)
        {:error, reason}
    end
  end

  @doc """
  After the observer of `subscription` exited: subscribes again, starting a
  new observer, whose current entry starts again from `:pending`. The
  PubSub subscription is kept.
  """
  @spec resubscribe(Subscription.t()) :: {:ok, Subscription.t()} | {:error, term()}
  def resubscribe(%Subscription{} = subscription) do
    Process.demonitor(subscription.ref, [:flush])
    attach(subscription.source, subscription.key, subscription.opts)
  end

  @doc "Ends a subscription. The observer stops after its grace period if it was the last."
  @spec unsubscribe(Subscription.t()) :: :ok
  def unsubscribe(%Subscription{} = subscription) do
    Process.demonitor(subscription.ref, [:flush])
    Phoenix.PubSub.unsubscribe(Macus.PubSub, pubsub_topic(subscription.source, subscription.key))
    GenServer.cast(subscription.observer, {:unsubscribe, self()})
  end

  # An observer may be stopping at the moment it is found; a few attempts
  # find or start the next one.
  defp attach(source, key, opts, attempts \\ 3) do
    with {:ok, pid} <- Observers.ensure(source, key, opts) do
      try do
        {:ok, seq, current} =
          GenServer.call(pid, {:subscribe, self(), Keyword.get(opts, :subscriber)})

        {:ok,
         %Subscription{
           source: source,
           key: key,
           opts: opts,
           topic: source.topic(key),
           observer: pid,
           ref: Process.monitor(pid),
           seq: seq,
           current: current
         }}
      catch
        :exit, _ when attempts > 1 -> attach(source, key, opts, attempts - 1)
        :exit, reason -> {:error, reason}
      end
    end
  end

  @doc """
  An Incus client for an observer, on the owner's `incus.sock` through
  `Macus.MCP.IncusHost`, as the server's own `principal`. Observers read
  Incus with the server's access; who may cause that is decided when a
  topic is joined. `opts` reach `Macus.MCP.IncusHost.client/2`.
  """
  @spec incus_client(String.t(), keyword()) :: {:ok, Opsmaru.Incus.t()} | {:error, term()}
  def incus_client(principal, opts \\ []) do
    env = Application.get_env(:macus, Macus.MCP.IncusHost, []) |> Macus.Auth.owner_defaults()

    caller = %TamaMCP.Context{
      principal: principal,
      owner_key: Keyword.get(env, :owner_key),
      scopes: []
    }

    Macus.MCP.IncusHost.client(caller, opts)
  end

  @doc """
  When a reader renews streams with lifetime `stream_ms` that opened no
  earlier than `opened_at` (monotonic milliseconds): half the lifetime, at
  most 60 s, before it ends.

  The streams end themselves at their lifetime, and an exec can be signalled
  to end only through its control stream, so that margin is how late a
  stalled reader can be and still end what it holds before its lifetime does.
  """
  @spec renew_at(integer(), pos_integer()) :: integer()
  def renew_at(opened_at, stream_ms),
    do: opened_at + stream_ms - min(div(stream_ms, 2), 60_000)

  @doc "The most sockets open at once."
  @spec max_sockets() :: pos_integer()
  def max_sockets do
    case Keyword.get(Application.get_env(:macus, __MODULE__, []), :max_sockets) do
      max when is_integer(max) and max > 0 -> max
      _ -> @max_sockets
    end
  end
end
