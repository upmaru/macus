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

  @doc "The socket registry and the certificate revocation sweeper."
  @spec child_specs() :: [Supervisor.child_spec()]
  def child_specs do
    [Macus.Live.Sockets, Macus.Live.Revocation]
  end

  @doc "The most sockets open at once."
  @spec max_sockets() :: pos_integer()
  def max_sockets do
    case Keyword.get(Application.get_env(:macus, __MODULE__, []), :max_sockets) do
      max when is_integer(max) and max > 0 -> max
      _ -> @max_sockets
    end
  end
end
