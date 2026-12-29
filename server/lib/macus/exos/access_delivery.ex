defmodule Macus.ExOS.AccessDelivery do
  @moduledoc """
  Keeps the list of agent projects in the VM equal to the one of this Mac.

  At intervals this process asks the daemon for the full report of the VM and
  gives it to `Macus.Store.ExOSAccess`, which records it and says which list the
  VM should have. If that one is not in force, the process signs it for the
  present start of the VM (`Macus.ExOS.AccessList`) and sends it. The answer is
  a report too, and is treated the same way. `kick/1` asks for a check at once,
  for example because the owner closed a project.

  The report always comes from the daemon's private route and never from
  runtime health, which can be a minute old and has only two words. Without a
  report nothing is recorded or sent. So after a lost answer, or a start of
  this server, the report says whether the list has arrived.

  This does not depend on the route of the agents.

  ## Configuration

  It uses the source of the seed of `Macus.ExOS.SeedDelivery`, so that both name
  the same host and gateway, and the first key of the seed signs. No release
  sets that source yet, and without it this process does not start.
  `config :macus, Macus.ExOS.AccessDelivery, interval_ms: ...` changes how often
  the report is read.

  No list, project or key is logged or kept in this process.
  """

  use GenServer

  require Logger

  alias Macus.ExOS.{AccessList, SeedDelivery}
  alias Macus.{Configuration, Runtime, Store}
  alias Macus.Runtime.{Client, Response}
  alias Macus.Store.ExOSAccess

  @interval 30_000
  @longest 300_000
  # Longer than the daemon waits for the VM (55 s).
  @timeout 60_000
  # Lists in one check. A new certificate needs up to three: the present list,
  # one that asks for it, and one that revokes the earlier certificate.
  @most 4

  @typedoc """
  What the last check found. Only the outcomes after `:unsupported` are
  failures.
  """
  @type outcome ::
          :current | :delivered | :not_ready | :unsupported | :no_seed | :refused | :failed

  @doc "The delivery process of a serving gateway, if the source of a seed is configured."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(%Macus.Gateway{state: state, uid: uid}) do
    case Application.get_env(:macus, SeedDelivery, [])[:seed] do
      nil ->
        []

      {_module, _function, _args} = seed ->
        {:ok, client} = Client.new(state, uid)
        env = Application.get_env(:macus, __MODULE__, [])
        opts = [state: state, client: client, seed: seed] ++ Keyword.take(env, [:interval_ms])
        [{__MODULE__, opts}]
    end
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: name(Keyword.fetch!(opts, :state)))

  defp name(state),
    do: {:via, Registry, {Store.registry(), {__MODULE__, Configuration.gateway_dir(state)}}}

  @doc """
  Compares with the VM soon, also while it waits after failures. Does nothing
  without the process.
  """
  @spec kick(Configuration.t()) :: :ok
  def kick(state), do: GenServer.cast(name(state), :check)

  @impl true
  def init(opts) do
    state = %{
      state: Keyword.fetch!(opts, :state),
      client: Keyword.fetch!(opts, :client),
      seed: Keyword.fetch!(opts, :seed),
      interval: Keyword.get(opts, :interval_ms, @interval),
      failures: 0,
      outcome: nil,
      timer: nil
    }

    {:ok, state, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_cast(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_info(:check, state), do: {:noreply, check(state)}

  defp check(state) do
    outcome = guarded(state)
    if outcome != state.outcome, do: log(outcome)
    failures = if outcome in [:no_seed, :refused, :failed], do: state.failures + 1, else: 0
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :check, delay(state.interval, failures))
    %{state | outcome: outcome, failures: failures, timer: timer}
  end

  @doc false
  # The first retry comes at the usual interval, because a lost answer or a
  # restart of the VM is over by then. Later ones wait longer each time.
  def delay(interval, failures),
    do: min(interval * Integer.pow(2, min(max(failures - 1, 0), 10)), max(interval, @longest))

  # An exception could carry the key into a crash report.
  defp guarded(state) do
    compare(state)
  catch
    _, _ -> :failed
  end

  defp compare(%{seed: {module, function, args}} = state) do
    with {:ok, report} <- report(state.client),
         {:ok, %{gateway: _, host_id: _, keys: [_ | _]} = values} <- apply(module, function, args) do
      bring_in_line(state, values, report, 0)
    else
      outcome when outcome in [:not_ready, :unsupported] -> outcome
      _ -> :no_seed
    end
  end

  defp report(client) do
    with {:ok, %Response{status: 200, body: body}} <- Runtime.exos_incus_access(client, timeout()),
         {:ok, %{"state" => state} = report} <- Jason.decode(body) do
      if state == "absent", do: :unsupported, else: {:ok, report}
    else
      # Stopped, starting or upgrading, or the VM does not answer.
      _ -> :not_ready
    end
  end

  defp bring_in_line(state, values, report, sent) do
    case Store.run(state.state, fn -> ExOSAccess.next(report) end) do
      {:ok, %{in_force: true}} ->
        if sent == 0, do: :current, else: :delivered

      {:ok, %{list: list}} when sent < @most ->
        with {:ok, report} <- deliver(state.client, values, list, report["start"]),
             do: bring_in_line(state, values, report, sent + 1)

      # The VM has no seed yet, or its program does not answer.
      {:error, :no_report} when sent == 0 ->
        :not_ready

      _ ->
        :failed
    end
  end

  defp deliver(client, values, list, start) do
    claims = %{
      issuer: values.gateway,
      target: values.host_id,
      issued_at: System.os_time(:millisecond),
      start: start,
      revision: list.revision,
      generation: list.generation,
      projects: list.projects,
      revoked: list.revoked
    }

    with {:ok, text} <- AccessList.sign(hd(values.keys).signer, claims),
         {:ok, %Response{status: 200, body: body}} <-
           Runtime.deliver_incus_access(client, text, timeout()),
         {:ok, %{} = report} <- Jason.decode(body) do
      {:ok, report}
    else
      {:ok, %Response{status: status}} when status in 400..499 -> :refused
      _ -> :failed
    end
  end

  defp timeout, do: [timeout_ms: @timeout]

  defp log(:delivered), do: Logger.info("List of agent projects delivered to the appliance")

  defp log(:no_seed),
    do: Logger.warning("List of agent projects not delivered: this Mac has no valid seed")

  defp log(:refused),
    do: Logger.warning("List of agent projects not delivered: the appliance refused it")

  defp log(:failed),
    do: Logger.warning("List of agent projects not delivered: no success reported, retrying")

  defp log(_), do: :ok
end
