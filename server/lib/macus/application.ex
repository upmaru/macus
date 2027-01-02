defmodule Macus.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, args) do
    # The runtime is checked first, before anything reads or changes the
    # state. `:supports` replaces `:crypto.supports/1` in tests.
    supports = Keyword.get(args, :supports, &:crypto.supports/1)

    # The public listener starts only when serving and after its preflight;
    # a failed preflight stops startup instead of falling back.
    with {:crypto, :ok} <- {:crypto, Macus.PostQuantum.check(supports)},
         {:gateway, {:ok, gateway}} <- {:gateway, Macus.Gateway.serving()},
         {:store, {:ok, store}} <- {:store, store(gateway)},
         {:control, :ok} <- {:control, control(store)} do
      # See https://elixir.hexdocs.pm/Supervisor.html
      # for other strategies and supported options
      opts = [strategy: :one_for_one, name: Macus.Supervisor]
      Supervisor.start_link(children(gateway, store), opts)
    else
      {:crypto, {:error, reason}} ->
        Logger.error("Macus did not start: " <> Macus.PostQuantum.describe(reason))
        {:error, reason}

      {:gateway, {:error, reason}} ->
        Logger.error("Macus gateway did not start: " <> Macus.Gateway.describe(reason))
        {:error, {:gateway, reason}}

      {:store, {:error, reason}} ->
        Logger.error("Macus store did not start: " <> Macus.Store.describe(reason))
        {:error, {:store, reason}}

      {:control, {:error, reason}} ->
        Logger.error("Macus control socket did not start: " <> Macus.Control.describe(reason))
        {:error, {:control, reason}}
    end
  end

  defp control(nil), do: :ok
  defp control(%Macus.Store{} = store), do: Macus.Control.preflight(store)

  # The store is prepared (its file checked or created 0600) only when a
  # state is served, after the gateway preflight and before any child starts.
  defp store(nil), do: {:ok, nil}

  defp store(%Macus.Gateway{state: state, uid: uid}),
    do: Macus.Store.prepare(state, uid, Application.get_env(:macus, Macus.Store, []))

  @doc """
  The application children in start order. The store (its repo, migrations,
  import and actors) starts before the owner's control socket, the access
  log, live sockets, Docker, the endpoint and the gateway listeners, so no
  request reaches a handler before the store is ready.
  """
  @spec children(Macus.Gateway.t() | nil, Macus.Store.t() | nil) :: [Supervisor.child_spec()]
  def children(gateway, store) do
    [
      MacusWeb.Telemetry,
      {Phoenix.PubSub, name: Macus.PubSub},
      {Registry, keys: :unique, name: Macus.Store.registry()},
      Macus.Auth.Bearer
    ] ++
      store_children(store) ++
      access_log_children(gateway) ++
      Macus.Auth.Streams.child_specs() ++
      Macus.Live.child_specs() ++
      Macus.Proxy.child_specs() ++
      Macus.Incus.child_specs(gateway) ++
      dex_children(gateway) ++
      Macus.Docker.child_specs(gateway) ++
      Macus.ExOS.SeedDelivery.child_specs(gateway) ++
      Macus.Incus.Access.Delivery.child_specs(gateway) ++
      Macus.Incus.Images.child_specs(gateway) ++
      Macus.ExOS.OwnerGrantsDelivery.child_specs(gateway) ++
      Macus.Access.Opening.child_specs(gateway) ++
      [MacusWeb.Endpoint] ++
      Macus.Gateway.children(gateway)
  end

  defp store_children(nil), do: []

  defp store_children(%Macus.Store{} = store),
    do: Macus.Store.child_specs(store) ++ Macus.Control.child_specs(store)

  # The access log records native exchanges only while serving. It is a
  # temporary child that returns `:ignore` when STATE/logs is unsafe, so
  # failing to log never stops the gateway. It attaches before the listener
  # starts, so the first exchange is recorded.
  defp access_log_children(nil), do: []
  defp access_log_children(%Macus.Gateway{} = gateway), do: [{Macus.Proxy.AccessLog, gateway}]

  # The operation index starts with the serving gateway, owned by its user
  # and under its state directory. Without a serving gateway it starts only
  # when explicitly enabled, so a default start opens or creates nothing. It
  # is a temporary child, so an index failure never stops the server.
  defp dex_children(%Macus.Gateway{} = gateway),
    do: Macus.Dex.children(Application.get_env(:macus, Macus.Dex, []), gateway)

  defp dex_children(nil) do
    state =
      case Macus.Configuration.new(Application.get_env(:macus, :state_dir)) do
        {:ok, config} -> config
        {:error, _} -> nil
      end

    Macus.Dex.children(Application.get_env(:macus, Macus.Dex, []), state)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    MacusWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
