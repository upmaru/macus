defmodule Macus.Docker.Supervisor do
  @moduledoc """
  The Docker processes, under their own supervisor (design decision 10 of
  `add-docker-engine`):

    * `Macus.Docker.Relays`, the relay registry the library registers every
      Docker stream in;
    * `Macus.Docker.Readiness`, the engine snapshot cache;
    * `Macus.Docker.Engine`, the serialized engine lifecycle;
    * `Macus.Docker.Revocation`, which ends the streams of certificates
      trust no longer grants `docker`.

  The application starts it as a temporary child, so repeated crashes here
  stop Docker alone: its requests then get Docker-shaped 503s, and Incus,
  runtime and MCP keep serving.
  """

  use Supervisor

  def start_link(%Macus.Gateway{} = gateway),
    do: Supervisor.start_link(__MODULE__, gateway, name: __MODULE__)

  @impl true
  def init(%Macus.Gateway{state: state, uid: uid}) do
    env = Application.get_env(:macus, Macus.Docker, [])

    config =
      %{
        state: state,
        uid: uid,
        owner_key:
          Keyword.get_lazy(
            Application.get_env(:macus, Macus.Proxy, []),
            :owner_key,
            fn -> Macus.Auth.owner_key(uid) end
          ),
        readiness: Macus.Docker.Readiness
      }
      |> Map.merge(Map.new(Keyword.take(env, [:incus_socket, :catalog, :shares, :dialer, :ttl])))

    native = Macus.Docker.Native.prepare(config, Macus.NativeInit.path())
    config = Map.put(config, :native_template, native)

    children = [
      {Registry, keys: :duplicate, name: Macus.Docker.registry()},
      {Macus.Docker.Readiness,
       observe: fn -> Macus.Docker.Engine.observe(config) end, exchange_events: true},
      {Macus.Docker.Engine, config: config},
      {Macus.Docker.Forwarding, config: config, native_source: Macus.Docker.Forwarding.Native},
      {Macus.Docker.Revocation, registry: Macus.Docker.registry()}
    ]

    children = if native, do: children ++ [Macus.Docker.Maintenance], else: children

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 3, max_seconds: 5)
  end
end
