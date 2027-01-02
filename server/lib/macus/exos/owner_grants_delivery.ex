defmodule Macus.ExOS.OwnerGrantsDelivery do
  @moduledoc """
  Keeps exOS's owner grants in line with what each agent may do
  (`Macus.Access.Grants`). One process per state makes every change, so no
  two of them meet.

  ## Agreement

  `add/5` connects an agent client. When the owner allows changes while agents
  use exOS, the token is issued only after exOS has the grants in force.
  If exOS refuses them or does not answer, no token is issued and the agent
  keeps the access it had. An agent that already has the same agreement needs
  no answer from exOS.

  If the only reason is that exOS does not use the new baseline yet, the command
  waits for it (`confirmed/3`). An agreement whose command failed always ends, so
  none comes into force after the owner was told that it did not.

  ## Withdrawal

  The store records what an agent lost together with the end of its token.
  A project that an agent loses is recorded in the same way
  (`Macus.Access.Projects`). This process then takes it out of exOS, at once
  after a request on the control socket (`kick/1`) and otherwise at intervals,
  longer ones after a failure. It also asks for the instance reads of each
  connected agent, and for a project that the owner gave to an agent, in which
  the agent can then do what it may do in its others. An agent without a project
  has nothing at exOS.

  ## One exchange

  1. Read exOS's policy. Settle with its revision and digest what became of an
     earlier document whose answer was lost.
  2. Compute the next document from the one exOS has. If nothing differs and no
     lost document can still arrive, exOS confirms everything as it is.
  3. Otherwise store the revision and digest of the next one, and send it once.
  4. If its answer is lost, read the policy once more. If exOS does not have it
     by then, it is not known. It is not sent again. A later exchange sends a
     newer one, after which exOS can no longer accept the lost one.

  ## An entry that goes too far

  After a restored data disk exOS can have entries that allow more than the owner
  agreed to for an agent, or more than the baseline. Macus puts a narrower one in the
  place of each (`Macus.ExOS.OwnerGrants.standing/5`), and the agent keeps its token and its
  agreement. This needs the agreement in force for the present route, a valid token for
  it, and a document in exOS from after the agreement. Otherwise the access ends and
  the owner has to agree again.

  The document with the narrower entry gives this agent nothing more. Another exchange
  follows at once if the owner wants more for it by now, such as an image that was
  added since.

  ## With the baseline

  exOS takes no document of which an entry goes beyond the baseline. So this
  process and `Macus.ExOS.BaselineDelivery` take turns, each on its own record in
  the store (`Macus.Store.ExOSBaselines`):

    * It records what each document that exOS has names. What the owner no longer
      wants leaves the owner grants at once, and the baseline after that.
    * Nothing new gets into the owner grants while another baseline is on its way.
      Once exOS uses that one, `compare/1` asks for the new things. Until then they
      wait (`policy_baseline_pending`). `policy_outside_baseline` is only for what the
      baseline in force does not allow.

  Each one wakes the other with a message and never waits for its answer. If a
  wake-up is lost, for example in a stop, the next check finds the same in the store.

  ## Configuration

  It uses the client of `Macus.MCP.ExOS`, which no release sets yet. Without
  it this process does not start, nothing is sent, and allowing changes on the
  exOS route fails.
  """

  use GenServer

  require Logger

  alias Macus.{Configuration, Repo, Store}
  alias Macus.Access.{Agents, Grants, Members}
  alias Macus.ExOS.{Client, OwnerGrants, Permitted, Policy, SeedDelivery}
  alias Macus.Store.{Actor, ExOSBaselines, WorkloadRoutes}

  @interval 30_000
  @longest 300_000
  # The `macus` command waits 30 seconds for the control socket.
  @agreement_ms 20_000
  @request_ms 5_000
  @verify_ms 300_000
  @limits ~w(policy_too_large policy_selector_limit policy_grant_limit)
  # exOS reads a new baseline within five seconds. Each look is a request to exOS.
  @again_ms 1_000
  @pending {:error, {:not_sent, "policy_baseline_pending"}}
  @shown_ms 2_000
  @settle_ms 5_000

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
  Adds an agent client as `Macus.Access.Agents.add/4` does, for changes
  on the exOS route after exOS has the grants. Runs in the caller's
  `Macus.Store.run/2`.
  """
  @spec add(Configuration.t(), non_neg_integer(), term(), term(), keyword()) ::
          {:ok, String.t(), Macus.Access.Agent.t()} | {:error, term()}
  def add(state, uid, name, allow_changes, opts) do
    if allow_changes == true and WorkloadRoutes.current() == "exos" do
      with :ok <- Agents.valid_name(name), do: agree(state, name, opts)
    else
      Agents.add(uid, name, allow_changes, opts)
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

  @doc "Compares everything with exOS soon, because exOS uses another baseline now."
  @spec compare(Configuration.t()) :: :ok
  def compare(state), do: GenServer.cast(name(state), :compare)

  @doc """
  Compares with exOS now and waits for it, for a few seconds at most. So the
  owner is told what became of a change that exOS confirms at once. What it
  waited for goes on after that. Does nothing on the direct route.
  """
  @spec settle(Configuration.t(), timeout()) :: :ok
  def settle(state, wait_ms \\ @settle_ms) do
    if WorkloadRoutes.current() == "exos", do: GenServer.call(name(state), :check, wait_ms)
    :ok
  catch
    :exit, _ -> :ok
  end

  @typedoc """
  What an agent can do in one project:

    * `working`: the policy that exOS has in force allows it.
    * `waiting`: exOS does not allow it yet. Macus asks for it, and it would. Or
      exOS does not use the baseline yet that decides about it.
    * `refused`: exOS does not allow it, and with its policy as it is that stays
      so. Or it refused the last grants that Macus sent.
    * `unknown`: exOS did not say.
  """
  @type reach :: String.t()

  @typedoc """
  What exOS says when the owner asks what agents can do. `reach` takes a
  principal and `look` or `changes`, and gives the state of each of its projects.
  """
  @type view :: %{
          optional(:problem) => :invalid_policy,
          answers: boolean(),
          reach: (String.t(), String.t() -> %{String.t() => reach()})
        }

  @doc """
  Asks exOS for its policy, once for all agents. A refusal or an unreadable
  policy is an answer too, but says nothing about an agent. `reach` runs in
  the caller's `Macus.Store.run/2`.
  """
  @spec view({module(), atom(), list()} | nil) :: view()
  def view(client \\ Application.get_env(:macus, Macus.MCP.ExOS, [])[:client]) do
    with {module, function, args} <- client,
         {:ok, %Client{} = client} <- apply(module, function, args) do
      case Policy.report(client, @shown_ms) do
        :invalid_policy -> %{answers: true, reach: &unknown/2, problem: :invalid_policy}
        {:ok, policy} -> %{answers: true, reach: &reach(client, policy, &1, &2)}
        {:error, {outcome, _code}} -> %{answers: outcome == :refused, reach: &unknown/2}
      end
    else
      _ -> %{answers: false, reach: &unknown/2}
    end
  catch
    _, _ -> %{answers: false, reach: &unknown/2}
  end

  @doc "Whether exOS answers now (`view/1`)."
  @spec exos_answers?({module(), atom(), list()} | nil) :: boolean()
  def exos_answers?(client \\ Application.get_env(:macus, Macus.MCP.ExOS, [])[:client]),
    do: view(client).answers

  defp unknown(principal, _access),
    do: Map.new(Members.projects(principal), &{&1, "unknown"})

  # Grants in a form that Macus does not know say nothing.
  defp reach(client, policy, principal, access) do
    states(client, policy, principal, access)
  rescue
    _ -> unknown(principal, access)
  end

  defp states(client, policy, principal, access) do
    wanted = Grants.wanted(principal, access)
    caller = %{gateway: client.gateway, principal: principal, target: client.target}
    allowed = &Permitted.projects(&1, access, caller, wanted.operations)
    working = allowed.(policy)

    %{coming: late} = ExOSBaselines.bounds(policy.baseline)

    coming =
      if wanted.projects -- working == [] or Store.OwnerGrants.refused?(),
        do: [],
        else: allowed.(expected(policy, wanted, client))

    Map.new(wanted.projects, fn project ->
      cond do
        project in working -> {project, "working"}
        project in coming or coming?(project, late) -> {project, "waiting"}
        true -> {project, "refused"}
      end
    end)
  end

  # The policy that exOS has once it took the next document. Without owner
  # grants it has none in force yet.
  defp expected(policy, wanted, client) do
    open = Grants.open()
    kind = &{&1.principal, &1.access}

    # The next comparison asks for the reads of a new agent. One without a project
    # does not get here.
    open =
      if wanted.access == "look" and kind.(wanted) not in Enum.map(open, kind),
        do: open ++ [wanted],
        else: open

    scope = Grants.scope()
    next = next(client, policy, open, scope)
    next = further(client, policy, open, scope, next) || next
    first? = policy.status == "policy_incomplete" and is_nil(policy.document)
    status = if first?, do: "active", else: policy.status
    document = next.document

    # A locally rejected addition cannot become active on the next comparison.
    case Policy.checked(document) do
      {:ok, _} -> %{policy | status: status, document: document}
      {:error, _} -> policy
    end
  end

  # Whether a baseline on its way can still bring `project`.
  defp coming?(_project, :all), do: true
  defp coming?(project, projects), do: project in projects

  # The next document for the `open` grants, and what is not in it: `late` for which a
  # baseline is on its way, and `unmet`, which the one in force does not allow.
  # `base` is the same with the approvers that exOS has. `own` are the projects for
  # which Macus wrote the approver entry in the next one.
  defp next(client, policy, open, scope) do
    %{gateway: gateway, target: target} = client
    bounds = ExOSBaselines.bounds(policy.baseline)
    policy = Map.put(policy, :wanted, bounds.wanted)

    {entries, unmet} =
      OwnerGrants.next(%{policy | baseline: bounds.baseline}, open, scope, gateway, target)

    # While another baseline is on its way, what exOS has stays or goes.
    entries =
      if bounds.coming == :all,
        do: OwnerGrants.withdrawals(policy, open, scope, gateway, target),
        else: entries

    late? = fn grant -> Enum.any?(grant.projects ++ grant.asked, &coming?(&1, bounds.coming)) end
    {late, unmet} = Enum.split_with(unmet, late?)

    revision = Store.OwnerGrants.next_revision(policy.revision)
    base = OwnerGrants.document(policy, entries, revision, Policy.host(client))
    own = Store.OwnerGrants.approvers(policy.revision, policy.digest)

    {document, own} =
      OwnerGrants.with_owner(base, bounds.baseline, scope.open, target, own)

    %{entries: entries, unmet: unmet, late: late, base: base, document: document, own: own}
  end

  # With what the owner wants now, and the whole baseline of exOS.
  defp bounded(policy),
    do: Map.put(policy, :wanted, ExOSBaselines.bounds(policy.baseline).wanted)

  # The document after `next`, if `next` only narrows an entry and the agent still gets
  # more then. Otherwise nil.
  defp further(client, policy, open, scope, next) do
    bounded = bounded(policy)
    standing = &OwnerGrants.standing(bounded, &1, scope, client.gateway, client.target)
    active = Enum.filter(open, &(&1.current_state == "active"))

    if Enum.any?(active, &match?({:narrow, _}, standing.(&1))) do
      later = next(client, %{policy | document: next.document, not_permitted: []}, open, scope)
      if later.entries != next.entries, do: later
    end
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
  def handle_cast(:compare, state), do: {:noreply, check(%{state | verified_at: nil})}

  @impl true
  def handle_info(:check, state), do: {:noreply, check(state)}
  # A late message of a connection that was given up.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call(:check, _from, state), do: {:reply, :ok, check(state)}

  def handle_call({:agree, name, opts, deadline}, _from, state) do
    answer =
      if now() < deadline,
        do: guarded(fn -> agreement(state, name, opts, deadline) end),
        else: {:error, {:not_sent, "timeout"}}

    state = recheck_limits(state, answer)

    answer =
      with {:error, {outcome, code}} when outcome in [:not_sent, :refused, :unknown] <- answer,
           do: {:error, {:agreement, {outcome, code}}}

    {:reply, answer, schedule(state, 0)}
  end

  defp agreement(state, name, opts, deadline) do
    transaction(state, fn -> Grants.prepare!(DateTime.utc_now()) end)

    # The token is issued here, so that no check finds the grants without it.
    with :ok <- agreed(state, "agent:" <> name, deadline, 2),
         do: Store.run(state.state, fn -> Agents.add(state.uid, name, true, opts) end)
  end

  # What is left of an earlier access has to be gone first.
  defp agreed(state, principal, deadline, rounds) do
    case transaction(state, fn -> Grants.agree!(state.uid, principal) end) do
      {:ok, :active} ->
        :ok

      # Its agreement is in force already, and only another project is new. So the
      # answer does not matter here, unless it ended the agreement.
      {:ok, :widened} ->
        exchange(state, deadline)

        if transaction(state, fn -> Grants.agreed?(principal) end) or rounds == 0,
          do: :ok,
          else: agreed(state, principal, deadline, rounds - 1)

      {:ok, :requested} ->
        with :ok <- confirmed(state, deadline),
             do: transaction(state, fn -> Grants.agreement(principal) end)

      # What waits for a baseline then is of others, and no reason to stop.
      {:ok, :outstanding} when rounds > 0 ->
        with answer when answer in [:ok, @pending] <- exchange(state, deadline),
             do: agreed(state, principal, deadline, rounds - 1)

      {:ok, :outstanding} ->
        {:error, {:unknown, "withdrawal_outstanding"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # One exchange, and others while the agreement only waits for another baseline. Each
  # is a whole one, so it also takes away what agents lost meanwhile. This holds the
  # process no longer than the command waits for it anyway. The other process gets one
  # message and is not waited for: what exOS uses comes from exOS itself. The last
  # exchange still has the time of one request.
  defp confirmed(state, deadline, nudge? \\ true) do
    with @pending <- exchange(state, deadline),
         # Otherwise only something of another agent waits.
         true <- transaction(state, fn -> agreements() != [] end) do
      if nudge?, do: SeedDelivery.kick(state.state)

      if now() + @again_ms + @request_ms <= deadline do
        Process.sleep(@again_ms)
        confirmed(state, deadline, false)
      else
        {:error, failure} = @pending
        not_made(state, failure)
      end
    else
      false -> :ok
      answer -> answer
    end
  end

  defp check(state) do
    verify? = is_nil(state.verified_at) or now() - state.verified_at >= state.verify
    outcome = guarded(fn -> bring_in_line(state, now() + 3 * @request_ms, 3, verify?) end)
    if outcome != state.outcome, do: log(outcome)
    # Waiting for a baseline is no failure.
    failures = if outcome in [:ok, @pending], do: 0, else: state.failures + 1
    verified_at = if outcome == :ok and verify?, do: now(), else: state.verified_at
    state = recheck_limits(%{state | outcome: outcome, verified_at: verified_at}, outcome)
    schedule(state, failures)
  end

  # A withdrawal may have settled the last agent grant while the owner's
  # roles still don't fit. Verify again on the next scheduled comparison.
  defp recheck_limits(state, {:error, {:not_sent, code}}) when code in @limits,
    do: %{state | verified_at: nil}

  defp recheck_limits(state, _outcome), do: state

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
  defp bring_in_line(state, deadline, rounds, verify?, first? \\ true) do
    unsettled? =
      transaction(state, fn ->
        Grants.prepare!(DateTime.utc_now())

        Grants.unsettled?() or Store.OwnerGrants.open?() or
          (verify? and WorkloadRoutes.current() == "exos") or
          (first? and ExOSBaselines.leaving?())
      end)

    cond do
      not unsettled? ->
        :ok

      rounds == 0 ->
        {:error, {:unknown, "unsettled"}}

      true ->
        case compared(state, deadline) do
          :ok -> bring_in_line(state, deadline, rounds - 1, false, false)
          # In the last round the next comparison does it.
          :further -> bring_in_line(state, deadline, rounds - 1, rounds > 1, false)
          failure -> failure
        end
    end
  end

  # For a command, which does not wait for what others still get.
  defp exchange(state, deadline) do
    with :further <- compared(state, deadline), do: compare(state.state)
  end

  defp compared(state, deadline) do
    result = exchanged(state, deadline)
    if transaction(state, &ExOSBaselines.shorter?/0), do: SeedDelivery.kick(state.state)
    result
  end

  defp exchanged(state, deadline) do
    with {:ok, %Client{} = client} <- client(state),
         {:ok, policy} <- Policy.read(client, left(deadline)) do
      case transaction(state, fn -> plan!(client, policy) end) do
        {:put, change, document, result} ->
          with :ok <- put(state, client, change, document, deadline), do: result

        other ->
          other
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
    for grant <- agreements(), do: Grants.move!(grant, Actor.system(), event, code)
  end

  # Those that a command is still asking for.
  defp agreements,
    do:
      Enum.filter(
        Grants.open(),
        &(&1.access == "changes" and &1.current_state == "requested")
      )

  # What to send, for the policy that exOS has.
  defp plan!(client, policy) do
    Store.OwnerGrants.abandon!()
    seen!(client, policy)

    scope = Grants.scope()
    bounded = bounded(policy)

    for %{current_state: "active"} = grant <- Grants.open(),
        do:
          stand!(
            grant,
            OwnerGrants.standing(bounded, grant, scope, client.gateway, client.target),
            policy.revision
          )

    # Record what this policy shows before anything new is sent. Later it can be
    # too late: the next answer can be lost, or the next document may not fit.
    unless Store.OwnerGrants.open?(),
      do: settle!(policy.document, &OwnerGrants.taken?(policy, &1, client.gateway, client.target))

    open = Grants.open()
    next = next(client, policy, open, scope)
    %{entries: entries, unmet: unmet, late: late, document: document} = next

    # The owner is told now. The reads of an agent wait for another baseline, and so
    # does another project of an agreement that is in force. An agreement that is
    # `late` stays for its command, which waits or ends it (`confirmed/3`).
    for %{access: "changes", current_state: "requested"} = grant <- unmet,
        do: Grants.move!(grant, Actor.system(), "refuse", "policy_outside_baseline")

    # A refused request alone must not create a first document. An existing
    # document still needs its owner roles. After repair the requested read
    # stays unsettled, so bring_in_line/4 returns its own refusal.
    roles = document != next.base and (unmet ++ late == [] or not is_nil(policy.document))
    agreement? = Enum.any?(late, &(&1.access == "changes" and &1.current_state == "requested"))

    cond do
      entries != OwnerGrants.grants(policy.document) or Store.OwnerGrants.open?() or roles ->
        result =
          cond do
            agreement? -> @pending
            further(client, policy, open, scope, next) -> :further
            true -> :ok
          end

        plan_put!(client, policy, scope, next, result)

      # First, so that no other answer ends the command and leaves its agreement open.
      agreement? ->
        settle!(policy.document)
        @pending

      Enum.any?(unmet, &(&1.access == "look" or &1.current_state == "active")) ->
        settle!(policy.document)
        {:error, {:refused, "policy_outside_baseline"}}

      late != [] ->
        settle!(policy.document)
        @pending

      true ->
        settle!(policy.document)
        :ok
    end
  end

  # Records what exOS has for an active grant, before anything about it is sent. So a
  # project that the agent lost is one that exOS has to confirm, and Macus signs nothing
  # for the agent until then. Or it ends the access, and the owner has to agree again.
  defp stand!(_grant, :absent, _revision), do: :ok

  defp stand!(grant, {how, projects}, revision) do
    if (how == :held or narrowable?(grant)) and
         not (grant.access == "changes" and Store.OwnerGrants.before?(revision, grant)) do
      # A document that can still arrive may have those that are not there.
      projects =
        if Store.OwnerGrants.open?(), do: Enum.uniq(grant.projects ++ projects), else: projects

      Grants.see!(grant, projects)
    else
      stand!(grant, :lost, revision)
    end
  end

  defp stand!(grant, :lost, _revision),
    do: Grants.move!(grant, Actor.system(), "withdraw", "not_in_force")

  # Whether the store has the agreement for the present route, and the agent a token.
  defp narrowable?(%{access: "look"} = grant),
    do: Grants.connected?(grant.principal, DateTime.utc_now())

  defp narrowable?(grant),
    do:
      Grants.agreed?(grant.principal) and
        Grants.may_change?(grant.principal, DateTime.utc_now())

  # A new grant or a role repair must not prevent a withdrawal. Keep the
  # original error for the deferred work. Only record a revision and digest
  # for a document we can actually send and compare after a lost reply.
  # `result` is the answer once exOS has taken the document.
  defp plan_put!(client, policy, scope, %{document: document, own: own}, result) do
    case Policy.checked(document) do
      {:ok, _} ->
        stage!(document, own, result)

      {:error, {:not_sent, code}} = failure ->
        end_agreements!("refuse", code)

        with true <- code in @limits and not is_nil(policy.document),
             {reduced, own} = reduced(client, policy, scope),
             true <- reduced != policy.document or Store.OwnerGrants.open?(),
             reduced = %{reduced | "revision" => document["revision"]},
             {:ok, _} <- Policy.checked(reduced) do
          stage!(reduced, own, failure)
        else
          false -> failure
          {:error, _} = error -> error
        end
    end
  end

  # What exOS has, without all that has to go.
  defp reduced(client, policy, scope) do
    %{gateway: gateway, target: target} = client
    policy = bounded(policy)
    kept = OwnerGrants.withdrawals(policy, Grants.open(), scope, gateway, target)
    own = Store.OwnerGrants.approvers(policy.revision, policy.digest)
    # Without a baseline no approver is added.
    OwnerGrants.with_owner(%{policy.document | "grants" => kept}, %{}, scope.open, target, own)
  end

  defp stage!(document, own, result) do
    change = Store.OwnerGrants.create!(document["revision"], OwnerGrants.digest(document), own)
    {:put, change, document, result}
  end

  defp put(state, client, change, document, deadline) do
    case Policy.replace(client, document, left(deadline)) do
      :ok ->
        activated(state, client, change, document)

      {:error, {:unknown, code}} ->
        change = transaction(state, fn -> Store.OwnerGrants.answer!(change, "lose", code) end)

        case Policy.read(client, left(deadline)) do
          {:ok, %{revision: revision, digest: digest}}
          when revision == change.revision and digest == change.digest ->
            activated(state, client, change, document)

          _ ->
            transaction(state, fn -> end_agreements!("lose", code) end)
            {:error, {:unknown, code}}
        end

      {:error, {_outcome, code} = failure} ->
        transaction(state, fn -> Store.OwnerGrants.answer!(change, "refuse", code) end)
        not_made(state, failure)
    end
  end

  # exOS takes no earlier document after this one.
  defp activated(state, client, change, document) do
    transaction(state, fn ->
      seen!(client, %{revision: change.revision, digest: change.digest, document: document})
      settle!(document)
    end)

    :ok
  end

  # What exOS has, and so what became of a document whose answer was lost. What it
  # names, the baseline has to keep (`Macus.Store.ExOSBaselines`).
  defp seen!(client, %{revision: revision, digest: digest, document: document}) do
    own = Store.OwnerGrants.approvers(revision, digest)
    Store.OwnerGrants.seen!(revision, digest, OwnerGrants.names(document, own, client.target))
  end

  # Records what exOS has, once no other document can still arrive. A grant
  # that began to end meanwhile is still in the document, so it stays open. So
  # does one with a project that its agent lost meanwhile. `taken?` says
  # whether a requested grant is there. In a document that Macus has just
  # compared with what it wants, any entry of the grant shows that.
  defp settle!(document, taken? \\ nil) do
    taken? = taken? || (&OwnerGrants.has?(document, &1))
    scope = Grants.scope()

    for grant <- Grants.open() do
      has? = OwnerGrants.has?(document, grant)
      beyond? = OwnerGrants.beyond?(document, grant, scope)

      cond do
        grant.current_state in ["withdrawing", "unanswered"] ->
          unless has?, do: Grants.move!(grant, Actor.system(), "confirm")

        beyond? ->
          grant

        grant.current_state == "requested" and taken?.(grant) ->
          grant |> Grants.narrow!(scope) |> Grants.move!(Actor.system(), "activate")

        true ->
          grant = Grants.narrow!(grant, scope)

          Grants.got!(
            grant,
            Enum.filter(grant.asked, &OwnerGrants.holds?(document, grant, &1))
          )
      end
    end

    accesses!(document)
  end

  # An agent has a project once all of its grants cover it. An access that ended is
  # over once none of them has the project, and that is the case with this document.
  defp accesses!(document) do
    open = Grants.open()

    for %{principal: principal, agent_project: %{name: name}} = access <-
          Members.granting(),
        grants = Enum.filter(open, &(&1.principal == principal)),
        grants != [],
        Enum.all?(
          grants,
          &(&1.current_state == "active" and OwnerGrants.holds?(document, &1, name))
        ),
        do: Members.confirm!(access)

    Grants.confirm_ended!(document["revision"])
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

  defp log(@pending),
    do: Logger.info("Grants of agents wait until exOS uses the new baseline")

  defp log({:error, {_outcome, code}}),
    do: Logger.warning("Grants of agents at exOS are not settled (#{code}), retrying")

  defp left(deadline), do: (deadline - now()) |> min(@request_ms) |> max(0)
  defp now, do: System.monotonic_time(:millisecond)
end
