defmodule Macus.Ingress do
  @moduledoc """
  Owner policy for local HTTPS. Macus persists the intended routes and
  publishes its loopback listener only after the guest confirms the
  corresponding Caddy generation.
  """

  use GenServer

  alias Macus.Auth.Streams
  alias Macus.Docker.{Forwarding.Native, Readiness}
  alias Macus.Ingress.{Control, Listener, Routes}
  alias Opsmaru.Containers.Native, as: Containers

  @refresh_ms 2_000
  @token ~r/\A[0-9a-f]{64}\z/

  def child_specs(%Macus.Gateway{state: state, uid: uid}),
    do: [
      Supervisor.child_spec({Macus.Ingress.Supervisor, [state: state, uid: uid]},
        restart: :temporary
      )
    ]

  def child_specs(_gateway), do: []

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def status, do: GenServer.call(__MODULE__, :status)

  def configure(desired, authorization) do
    with :ok <- verify_routes(desired) do
      GenServer.call(__MODULE__, {:configure, desired, authorization})
    end
  end

  def certificate(state, uid) do
    with {:ok, %{"pem" => pem}} <- Control.request(state, uid, %{op: "ca"}),
         true <- is_binary(pem) and byte_size(pem) <= 8192,
         [{:Certificate, _, :not_encrypted}] <- :public_key.pem_decode(pem) do
      {:ok, %{pem: pem}}
    else
      _ -> {:error, :guest_unavailable}
    end
  rescue
    _ -> {:error, :guest_unavailable}
  end

  defp verify_routes(%{enabled: false}), do: :ok
  defp verify_routes(%{routes: []}), do: :ok

  defp verify_routes(%{routes: routes}) do
    with {:ok, inventory} <- inventory(),
         {_, []} <- Routes.confirm(routes, inventory) do
      :ok
    else
      {_present, missing} when is_list(missing) -> {:error, :publication_unconfirmed}
      _ -> {:error, :inventory_unavailable}
    end
  end

  @impl true
  def init(opts) do
    state = Keyword.fetch!(opts, :state)
    uid = Keyword.fetch!(opts, :uid)
    listener = Keyword.get(opts, :listener, Listener)
    inventory = Keyword.get(opts, :inventory, &inventory/0)
    {:ok, begin_monitoring(state, uid, listener, inventory)}
  end

  defp begin_monitoring(state, uid, listener, inventory) do
    {desired, health} =
      case Routes.load(state, uid) do
        {:ok, record} -> {record, :disabled}
        {:error, _} -> {nil, :invalid_state}
      end

    if desired, do: send(self(), :refresh)

    %{
      config: state,
      uid: uid,
      listener: listener,
      inventory: inventory,
      desired: desired,
      revision: 0,
      job: nil,
      applied: nil,
      missing: [],
      health: health
    }
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, public_status(state), state}

  def handle_call({:configure, desired, authorization}, {caller, _}, state) do
    if Process.alive?(caller) and "runtime.write" in authorization.scopes and
         Streams.invalid([{caller, authorization}], DateTime.utc_now()) == [] do
      save(desired, state)
    else
      {:reply, {:error, :unauthorized}, state}
    end
  end

  defp save(desired, %{desired: desired} = state) do
    {:reply, {:ok, public_status(state)}, state}
  end

  defp save(desired, state) do
    case Routes.save(state.config, state.uid, desired) do
      :ok ->
        next = %{
          withdraw(state)
          | desired: desired,
            revision: state.revision + 1,
            health: :pending,
            missing: []
        }

        send(self(), :refresh)
        {:reply, {:ok, public_status(next)}, next}

      _ ->
        # A failed sync after replacement can leave a newer record on disk.
        # Fence the prior generation before attempting to observe the record.
        next = withdraw(state)
        recovered = begin_monitoring(state.config, state.uid, state.listener, state.inventory)
        recovered = %{recovered | revision: next.revision + 1, job: next.job}
        {:reply, {:error, :unwritable}, recovered}
    end
  end

  @impl true
  def handle_info(:refresh, %{job: nil, desired: %{} = desired} = state) do
    {:noreply, work(state, fn -> observe(desired, state) end)}
  end

  def handle_info(:refresh, state), do: {:noreply, state}

  def handle_info({:ingress_result, pid, result}, %{job: {pid, monitor, revision}} = state) do
    Process.demonitor(monitor, [:flush])
    state = %{state | job: nil}

    if revision == state.revision do
      {:noreply, reconcile(result, state)}
    else
      send(self(), :refresh)
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, pid, _}, %{job: {pid, monitor, revision}} = state) do
    next = %{state | job: nil}

    if revision == state.revision do
      {:noreply, reconcile({:error, :unavailable}, next)}
    else
      send(self(), :refresh)
      {:noreply, next}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp work(state, fun) do
    receiver = self()
    {pid, monitor} = spawn_monitor(fn -> send(receiver, {:ingress_result, self(), fun.()}) end)
    %{state | job: {pid, monitor, state.revision}}
  end

  defp observe(%{enabled: false}, _state), do: {:stop, []}

  defp observe(%{routes: routes}, state) do
    with {:ok, snapshot} <- state.inventory.() do
      {live, missing} = Routes.confirm(routes, snapshot)
      missing = Enum.map(missing, & &1.host)

      case live do
        [] -> {:stop, missing}
        _ -> verify_or_apply(live, Routes.claims(live, snapshot), missing, state)
      end
    end
  end

  defp verify_or_apply(live, claims, missing, state) do
    with %{claims: ^claims, generation: generation} <- state.applied,
         {:ok, %{"active" => true, "generation" => ^generation}} <- control(state, "status") do
      {:active, claims, generation, missing}
    else
      _ -> {:apply, live, claims, missing}
    end
  end

  defp apply_routes(live, claims, missing, state) do
    with {:ok, %{"active" => true, "generation" => generation}} when is_binary(generation) <-
           Control.request(state.config, state.uid, %{op: "apply", routes: Routes.guest(live)}),
         true <- Regex.match?(@token, generation),
         {:ok, snapshot} <- state.inventory.(),
         {^live, []} <- Routes.confirm(live, snapshot),
         ^claims <- Routes.claims(live, snapshot) do
      {:active, claims, generation, missing}
    else
      {:error, _} = error -> error
      _ -> {:error, :publication_unconfirmed}
    end
  end

  defp stop(state, missing) do
    with {:ok, %{"active" => false}} <- control(state, "stop") do
      {:inactive, missing}
    else
      _ -> {:error, :guest_unavailable}
    end
  end

  defp reconcile({:apply, live, claims, missing}, state) do
    next = %{withdraw(state) | missing: missing, health: :pending}
    work(next, fn -> apply_routes(live, claims, missing, next) end)
  end

  defp reconcile({:stop, missing}, state) do
    next = %{withdraw(state) | missing: missing, health: :pending}
    work(next, fn -> stop(next, missing) end)
  end

  defp reconcile({:active, claims, generation, missing}, state) do
    health =
      case Listener.publish(state.listener, {state.revision, generation, claims}) do
        :ok -> :ready
        {:error, reason} -> reason
      end

    schedule(%{
      state
      | applied: %{claims: claims, generation: generation},
        missing: missing,
        health: health
    })
  end

  defp reconcile({:inactive, missing}, state) do
    next = %{withdraw(state) | health: :inactive, missing: missing}
    if state.desired.enabled, do: schedule(next), else: next
  end

  defp reconcile({:error, reason}, state), do: schedule(%{withdraw(state) | health: reason})

  defp schedule(state) do
    Process.send_after(self(), :refresh, @refresh_ms)
    state
  end

  defp withdraw(state) do
    Listener.withdraw(state.listener)
    %{state | applied: nil}
  end

  defp control(state, op), do: Control.request(state.config, state.uid, %{op: op})

  defp inventory do
    with {:ok, %{target: target}} <- Readiness.check(Readiness, 2_500),
         {:ok, rows} <- Containers.published_ports(target, timeout: 4_000),
         {:ok, inventory} <- Native.parse(rows) do
      {:ok, inventory}
    else
      _ -> {:error, :inventory_unavailable}
    end
  end

  defp public_status(state) do
    %{
      enabled: state.desired != nil and state.desired.enabled,
      routes: if(state.desired, do: state.desired.routes, else: []),
      missing: state.missing,
      state: state.health,
      port: Routes.port()
    }
  end
end
