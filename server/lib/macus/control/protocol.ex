defmodule Macus.Control.Protocol do
  @moduledoc """
  The control socket's Ranch protocol: Cowboy's HTTP/1.1 connection
  (`:cowboy_clear`) behind a peer UID check. A connection whose peer is not
  the owner (or whose credentials cannot be read) is closed without a
  response and without reading the request.
  """

  @behaviour :ranch_protocol

  # <sys/un.h>: SOL_LOCAL and LOCAL_PEERCRED; struct xucred is
  # {u_int cr_version; uid_t cr_uid; short cr_ngroups; gid_t cr_groups[16]}.
  @sol_local 0
  @local_peercred 1
  @xucred_size 76

  @impl true
  def start_link(ref, transport, opts) do
    {:ok, :proc_lib.spawn_link(__MODULE__, :connection, [self(), ref, transport, opts])}
  end

  @doc false
  def connection(parent, ref, transport, %{uid: uid} = opts) do
    {:ok, socket} = :ranch.handshake(ref)

    if peer_uid(socket) == {:ok, uid} do
      Process.flag(:trap_exit, true)
      :cowboy_http.init(parent, ref, socket, transport, :undefined, Map.delete(opts, :uid))
    else
      transport.close(socket)
    end
  end

  @doc "The UID of the process at the other end of a Unix socket."
  @spec peer_uid(:inet.socket()) :: {:ok, non_neg_integer()} | :error
  def peer_uid(socket) do
    case :inet.getopts(socket, [{:raw, @sol_local, @local_peercred, @xucred_size}]) do
      {:ok, [{:raw, @sol_local, @local_peercred, <<0::native-32, uid::native-32, _::binary>>}]} ->
        {:ok, uid}

      _ ->
        :error
    end
  end
end
