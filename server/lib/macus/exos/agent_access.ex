defmodule Macus.ExOS.AgentAccess do
  @moduledoc """
  Keeps exOS's owner grants in line with what each agent may do
  (`Macus.Store.AgentGrants`). One process per state makes every change, so no
  two of them meet.

  ## Agreement

  `add/5` connects an agent client. When the owner allows changes while agents
  use exOS, the token is issued only after exOS has the grants in force.
  If exOS refuses them or does not answer, no token is issued and the agent
  keeps the access it had. An agent that already has the same agreement needs
  no answer from exOS.

  ## Withdrawal

  The store records what an agent lost together with the end of its token.
  This process then takes it out of exOS, at once after a request on the
  control socket (`kick/1`) and otherwise at intervals, longer ones after a
  failure. It also asks for the instance reads of each connected agent.

  ## One exchange

  1. Read exOS's policy. Settle with its revision and digest what became of an
     earlier document whose answer was lost.
  2. Compute the next document from the one exOS has. If nothing differs and no
     lost document can still arrive, exOS confirms everything as it is.
  3. Otherwise store the revision and digest of the next one, and send it once.
  4. If its answer is lost, read the policy once more. If exOS does not have it
     by then, it is not known. It is not sent again. A later exchange sends a
     newer one, after which exOS can no longer accept the lost one.

  ## Configuration

  It uses the client of `Macus.MCP.ExOS`, which no release sets yet. Without
  it this process does not start, nothing is sent, and allowing changes on the
  exOS route fails.
  """

  use GenServer

  require Logger

  alias Macus.{Configuration, Repo, Store}
  alias Macus.ExOS.{Client, OwnerGrants, Policy}

  alias Macus.Store.{
    Actor,
    AgentClient,
    AgentClients,
    AgentGrants,
    PolicyChanges,
    WorkloadRoutes
  }

  @interval 30_000
  @longest 300_000
  # The `macus` command waits 30 seconds for the control socket.
  @agreement_ms 20_000
  @request_ms 5_000
  @verify_ms 300_000
  @shown_ms 2_000

  @typedoc """
  Why exOS does not have the grants: nothing left this Mac, exOS refused with
  a code, or it is not known.
  """
  @type failure :: {:not_sent | :refused | :unknown, String.t()}

  @doc "The process of a serving gateway, if an exOS client is configured."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(%Macus.Gateway{state: state, uid: uid}) do
    case Application.get_env(:macus, Macus.MCP.ExOS, [])[:client] do
      nil -> []
      client -> [{__MODULE__, state: state, uid: uid, client: client}]
    end
  end

  @doc """
  Options: `:state`, `:uid`, `:client` (`{module, function, args}`),
  `:interval_ms` and `:verify_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: name(Keyword.fetch!(opts, :state)))

  defp name(state),
    do: {:via, Registry, {Store.registry(), {__MODULE__, Configuration.gateway_dir(state)}}}

  @doc """
  Adds an agent client as `Macus.Store.AgentClients.add/4` does, for changes
  on the exOS route after exOS has the grants. Runs in the caller's
  `Macus.Store.run/2`.
  """
  @spec add(Configuration.t(), non_neg_integer(), term(), term(), keyword()) ::
          {:ok, String.t(), AgentClient.t()} | {:error, term()}
  def add(state, uid, name, allow_changes, opts) do
    if allow_changes == true and WorkloadRoutes.current() == "exos" do
      with :ok <- AgentClients.valid_name(name), do: agree(state, name, opts)
    else
      AgentClients.add(uid, name, allow_changes, opts)
    end
  end

  defp agree(state, name, opts) do
    GenServer.call(
      name(state),
      {:agree, name, opts, now() + @agreement_ms},
      @agreement_ms + 5_000
    )
  catch
    :exit, {:noproc, _} -> {:error, {:agreement, {:not_sent, "exos_unavailable"}}}
    :exit, _ -> {:error, {:agreement, {:unknown, "timeout"}}}
  end

  @doc "Compares with exOS soon, after something changed. Does nothing without the process."
  @spec kick(Configuration.t()) :: :ok
  def kick(state), do: GenServer.cast(name(state), :check)

  @doc """
  Whether exOS answers now, for the owner who asks what agents can do. It
  reads the policy, and a refusal is an answer too.
  """
  @spec exos_answers?({module(), atom(), list()} | nil) :: boolean()
  def exos_answers?(client \\ Application.get_env(:macus, Macus.MCP.ExOS, [])[:client]) do
    with {module, function, args} <- client,
         {:ok, %Client{} = client} <- apply(module, function, args) do
      case Policy.read(client, @shown_ms) do
        {:ok, _policy} -> true
        {:error, {outcome, _code}} -> outcome == :refused
      end
    else
      _ -> false
    end
  catch
    _, _ -> false
  end

  @impl true
  def init(opts) do
    state = %{
      state: Keyword.fetch!(opts, :state),
      uid: Keyword.fetch!(opts, :uid),
      client: Keyword.fetch!(opts, :client),
      interval: Keyword.get(opts, :interval_ms, @interval),
      failures: 0,
      outcome: :ok,
      timer: nil,
      # exOS can lose its policy at any time, so grants that need nothing are
      # compared too: at the start and then every so often.
      verify: Keyword.get(opts, :verify_ms, @verify_ms),
      verified_at: nil
    }

    {:ok, state, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_cast(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_info(:check, state), do: {:noreply, check(state)}
  # A late message of a connection that was given up.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:agree, name, opts, deadline}, _from, state) do
    answer =
      if now() < deadline,
        do: guarded(fn -> agreement(state, name, opts, deadline) end),
        else: {:error, {:not_sent, "timeout"}}

    answer =
      with {:error, {outcome, code}} when outcome in [:not_sent, :refused, :unknown] <- answer,
           do: {:error, {:agreement, {outcome, code}}}

    {:reply, answer, schedule(state, 0)}
  end

  defp agreement(state, name, opts, deadline) do
    transaction(state, fn -> AgentGrants.prepare!(DateTime.utc_now()) end)

    # The token is issued here, so that no check finds the grants without it.
    with :ok <- agreed(state, "agent:" <> name, deadline, 2),
         do: Store.run(state.state, fn -> AgentClients.add(state.uid, name, true, opts) end)
  end

  # What is left of an earlier access has to be gone first.
  defp agreed(state, principal, deadline, rounds) do
    case transaction(state, fn -> AgentGrants.agree!(state.uid, principal) end) do
      {:ok, :active} ->
        :ok

      {:ok, :requested} ->
        with :ok <- exchange(state, deadline),
             do: transaction(state, fn -> AgentGrants.agreement(principal) end)

      {:ok, :outstanding} when rounds > 0 ->
        with :ok <- exchange(state, deadline), do: agreed(state, principal, deadline, rounds - 1)

      {:ok, :outstanding} ->
        {:error, {:unknown, "withdrawal_outstanding"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check(state) do
    verify? = is_nil(state.verified_at) or now() - state.verified_at >= state.verify
    outcome = guarded(fn -> bring_in_line(state, now() + 3 * @request_ms, 3, verify?) end)
    if outcome != state.outcome, do: log(outcome)
    failures = if outcome == :ok, do: 0, else: state.failures + 1
    verified_at = if outcome == :ok and verify?, do: now(), else: state.verified_at
    schedule(%{state | outcome: outcome, verified_at: verified_at}, failures)
  end

  defp schedule(state, failures) do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :check, delay(state.interval, failures))
    %{state | failures: failures, timer: timer}
  end

  @doc false
  def delay(interval, failures),
    do: min(interval * Integer.pow(2, min(failures, 10)), max(interval, @longest))

  # An agent that was removed and added again needs two exchanges: exOS has to
  # confirm the end of the first access before the next one is asked for.
  defp bring_in_line(state, deadline, rounds, verify?) do
    unsettled? =
      transaction(state, fn ->
        AgentGrants.prepare!(DateTime.utc_now())

        AgentGrants.unsettled?() or PolicyChanges.open?() or
          (verify? and AgentGrants.open() != [])
      end)

    cond do
      not unsettled? ->
        :ok

      rounds == 0 ->
        {:error, {:unknown, "unsettled"}}

      true ->
        with :ok <- exchange(state, deadline),
             do: bring_in_line(state, deadline, rounds - 1, false)
    end
  end

  defp exchange(state, deadline) do
    with {:ok, %Client{} = client} <- client(state),
         {:ok, policy} <- Policy.read(client, left(deadline)) do
      case transaction(state, fn -> plan!(client, policy) end) do
        {:put, change, document} -> put(state, client, change, document, deadline)
        other -> other
      end
    else
      # Nothing was sent that changes the policy, whatever became of the read.
      {:error, {:refused, _code} = refusal} -> not_made(state, refusal)
      {:error, {_outcome, code}} -> not_made(state, {:not_sent, code})
      _ -> not_made(state, {:not_sent, "exos_unavailable"})
    end
  end

  defp client(%{client: {module, function, args}}), do: apply(module, function, args)

  defp not_made(state, {_outcome, code} = failure) do
    transaction(state, fn -> end_agreements!("refuse", code) end)
    {:error, failure}
  end

  defp end_agreements!(event, code) do
    for %{access: "changes", current_state: "requested"} = grant <- AgentGrants.open(),
        do: AgentGrants.move!(grant, Actor.system(), event, code)
  end

  # What to send, for the policy that exOS has.
  defp plan!(client, policy) do
    PolicyChanges.abandon!()
    PolicyChanges.compare!(policy.revision, policy.digest)

    for %{current_state: "active"} = grant <- AgentGrants.open(),
        not OwnerGrants.in_force?(policy, grant),
        do: AgentGrants.move!(grant, Actor.system(), "withdraw", "not_in_force")

    {entries, unmet} =
      OwnerGrants.next(policy, AgentGrants.open(), client.gateway, client.target)

    # The owner is told now. The reads of an agent wait for another baseline.
    for %{access: "changes"} = grant <- unmet,
        do: AgentGrants.move!(grant, Actor.system(), "refuse", "policy_outside_baseline")

    cond do
      entries != OwnerGrants.grants(policy.document) or PolicyChanges.open?() ->
        revision = PolicyChanges.next_revision(policy.revision)
        document = OwnerGrants.document(policy, entries, revision, client.target)
        {:put, PolicyChanges.create!(revision, OwnerGrants.digest(document)), document}

      Enum.any?(unmet, &(&1.access == "look")) ->
        settle!(policy.document)
        {:error, {:refused, "policy_outside_baseline"}}

      true ->
        settle!(policy.document)
        :ok
    end
  end

  defp put(state, client, change, document, deadline) do
    case Policy.replace(client, document, left(deadline)) do
      :ok ->
        activated(state, change, document)

      {:error, {:unknown, code}} ->
        change = transaction(state, fn -> PolicyChanges.answer!(change, "lose", code) end)

        case Policy.read(client, left(deadline)) do
          {:ok, %{revision: revision, digest: digest}}
          when revision == change.revision and digest == change.digest ->
            activated(state, change, document)

          _ ->
            transaction(state, fn -> end_agreements!("lose", code) end)
            {:error, {:unknown, code}}
        end

      {:error, {_outcome, code} = failure} ->
        transaction(state, fn -> PolicyChanges.answer!(change, "refuse", code) end)
        not_made(state, failure)
    end
  end

  # exOS takes no earlier document after this one.
  defp activated(state, change, document) do
    transaction(state, fn ->
      PolicyChanges.answer!(change, "activate")
      PolicyChanges.compare!(change.revision, change.digest)
      settle!(document)
    end)

    :ok
  end

  # Records what exOS has, once no other document can still arrive. A grant
  # that began to end meanwhile is still in the document, so it stays open.
  defp settle!(document) do
    for grant <- AgentGrants.open() do
      case {grant.current_state, OwnerGrants.has?(document, grant)} do
        {"requested", true} ->
          AgentGrants.move!(grant, Actor.system(), "activate")

        {ending, false} when ending in ["withdrawing", "unanswered"] ->
          AgentGrants.move!(grant, Actor.system(), "confirm")

        _ ->
          grant
      end
    end
  end

  # Raises when the store does not answer, which ends the exchange.
  defp transaction(state, fun) do
    {:ok, result} = Store.run(state.state, fn -> Repo.transaction(fun) end)
    result
  end

  # An exception could carry a document or a token into the log.
  defp guarded(fun) do
    fun.()
  catch
    _, _ -> {:error, {:unknown, "failed"}}
  end

  defp log(:ok), do: Logger.info("exOS has the grants of all agents as they should be")

  defp log({:error, {_outcome, code}}),
    do: Logger.warning("Grants of agents at exOS are not settled (#{code}), retrying")

  defp left(deadline), do: (deadline - now()) |> min(@request_ms) |> max(0)
  defp now, do: System.monotonic_time(:millisecond)
end
