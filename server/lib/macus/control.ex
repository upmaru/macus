defmodule Macus.Control do
  @moduledoc """
  The owner's administration socket, `STATE/server/control.sock`: HTTP/1.1
  over a Unix socket, created `0600` in the `0700` gateway directory.

  `Macus.Control.Protocol` closes every connection whose peer UID
  (`LOCAL_PEERCRED`, as `getpeereid`) is not the owner's before reading a
  byte, so only the owner's `macus` CLI reaches `Macus.Control.Router`.
  Requests there act as the owner actor. The gateway's TCP listener never
  routes `/control`, and the app never opens this socket.

  The listener starts after the store's children, so a request always finds
  a migrated store, and stops with them. The socket file is removed when the
  listener stops; a leftover socket of the owner from a crashed server is
  removed before listening, and any other file in its place refuses start.
  """

  import Bitwise

  alias Macus.{Configuration, PrivatePath, Store}

  # sockaddr_un.sun_path holds 104 bytes on macOS, with the terminator.
  @max_path 103

  @doc "The control socket of the selected state."
  @spec path(Configuration.t()) :: String.t()
  def path(%Configuration{} = state),
    do: Path.join(Configuration.gateway_dir(state), "control.sock")

  @doc """
  Checks that the control socket can be created for a prepared store:
  the path fits a Unix socket address and nothing but a leftover socket of
  the owner is in its place.
  """
  @spec preflight(Store.t()) :: :ok | {:error, term()}
  def preflight(%Store{state: state, uid: uid}) do
    path = path(state)
    real = PrivatePath.system_alias(path)

    cond do
      byte_size(real) > @max_path ->
        {:error, {:control_path_too_long, path}}

      true ->
        case File.lstat(real) do
          {:error, :enoent} ->
            :ok

          {:ok, %File.Stat{type: :other, uid: ^uid}} ->
            :ok

          {:ok, %File.Stat{mode: mode}} ->
            {:error, {:control_path_taken, path, band(mode, 0o7777)}}

          {:error, reason} ->
            {:error, {:control_path_unreadable, path, reason}}
        end
    end
  end

  @doc "A start failure as one line."
  @spec describe(term()) :: String.t()
  def describe({:control_path_too_long, path}),
    do:
      "the control socket path #{path} is longer than a Unix socket address allows; choose a shorter state directory"

  def describe({:control_path_taken, path, mode}),
    do:
      "#{path} exists and is not a socket of the owner (mode #{Integer.to_string(mode, 8)}); move it aside"

  def describe({:control_path_unreadable, path, reason}),
    do: "cannot inspect #{path}: #{:file.format_error(reason)}"

  def describe(reason), do: "control socket: #{inspect(reason)}"

  @doc "The listener child for a prepared store."
  @spec child_specs(Store.t()) :: [Supervisor.child_spec()]
  def child_specs(%Store{} = store) do
    [
      %{
        id: {__MODULE__, Configuration.gateway_dir(store.state)},
        start: {__MODULE__, :start_link, [store]},
        type: :supervisor
      }
    ]
  end

  @doc false
  def start_link(%Store{state: state, uid: uid} = store) do
    with :ok <- preflight(store) do
      path = PrivatePath.system_alias(path(state))
      remove_leftover(path, uid)
      ref = {__MODULE__, Configuration.gateway_dir(state)}

      transport = %{
        num_acceptors: 2,
        max_connections: 64,
        connection_type: :supervisor,
        socket_opts: [ip: {:local, path}, port: 0]
      }

      protocol = %{
        uid: uid,
        env: %{dispatch: dispatch(store)},
        connection_type: :supervisor,
        idle_timeout: 30_000
      }

      children = [
        # Started first and stopped last: removes the socket file once the
        # listener has closed it.
        %{id: :cleanup, start: {Macus.Control.Cleanup, :start_link, [{path, uid}]}},
        :ranch.child_spec(ref, :ranch_tcp, transport, Macus.Control.Protocol, protocol)
      ]

      with {:ok, pid} <- Supervisor.start_link(children, strategy: :rest_for_one) do
        # The directory is 0700, so nobody else could reach the socket
        # before this either.
        File.chmod!(path, 0o600)
        {:ok, pid}
      end
    end
  end

  defp remove_leftover(path, uid) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :other, uid: ^uid}} -> File.rm(path)
      _ -> :ok
    end
  end

  defp dispatch(store) do
    :cowboy_router.compile([
      {:_, [{:_, Plug.Cowboy.Handler, {Macus.Control.Router, %{store: store}}}]}
    ])
  end
end
