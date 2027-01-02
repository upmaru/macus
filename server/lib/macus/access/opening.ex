defmodule Macus.Access.Opening do
  @moduledoc """
  Carries out what the owner agreed to about the projects that Macus makes: it opens them
  for an agent, in the order of design decision 4 of `add-agent-repo-projects`, and takes
  cancelled ones away again. One process per state does it, so Macus makes or finishes
  only one at a time.

  ## Opening

  The owner's answer and the project are in the store before this starts
  (`Macus.Access.Projects.open/4`). At each look the process makes what is missing in
  Incus (`Macus.Incus.Project.make/2`) and then goes at most one step further. Each step
  is recorded, and only the record lets the next document have the project
  (`Macus.Access.Projects.list/1`):

  | `step` | What has to be there | What follows |
  | --- | --- | --- |
  | nil | The project in Incus | `made`. The list for the certificate gets it |
  | `made` | A fresh report of the VM has the present list, and the certificate covers it | `covered`. The baseline and the owner grants get it |
  | `covered` | The same once more, the baseline is in force, and exOS has confirmed an agent for it | The project is `active` |

  The other processes send the documents and wait for their answers:
  `Macus.Incus.Access.Delivery`, `Macus.ExOS.BaselineDelivery` and
  `Macus.ExOS.OwnerGrantsDelivery`. The last one also waits for the baseline. This one
  only wakes them. It keeps nothing that the store does not have, so after a stop of this
  server, of exOS or of the VM the next look goes on. The owner is never asked twice.

  Until the project is `active`, Macus sends no create for it (`Macus.MCP.ExOS`),
  although exOS may allow it a moment before that.

  While agents use the direct path, no owner grants are written. Then the project is
  `active` with the baseline, and its agent gets it at exOS after the switch.

  Only `opening` projects are made. One that was open and is gone from Incus, for example
  after a restored data disk, is the owner's decision.

  ## When it ends otherwise

    * Incus has a project of the same name that is not Macus's. Macus never made one then,
      so the opening is cancelled, and the owner is asked again. `name/2` has another name.
      If Macus had made it before, somebody replaced it. Then the opening stays and says so.
    * No agent of it has access any more. Then it is cancelled. On the direct path only
      the owner can take an agent out, which cancels it at once.
    * The owner cancels it.

  A cancelled one goes back in the opposite order. Once no owner grants, baseline or list
  has it any more, Macus takes it out of Incus (`Macus.Incus.Project.unmake/2`), if nothing
  of the owner is in it.

  ## Functions for the owner

  `name/2`, `approve/5`, `open/5`, `admit/4`, `dismiss/4`, `close/3` and `status/1` are for
  the owner's commands, which do not exist yet. Whoever calls one that gives an agent more
  has to have the confirmation of a person first. They run in the caller's
  `Macus.Store.run/2`.

  ## Configuration

  It starts where `Macus.Incus.Access.Delivery` does. `config :macus, Macus.Access.Opening,
  interval_ms: ...` changes how often it looks at the latest. Nothing that is logged has a
  name or an address.
  """

  use GenServer

  require Logger

  alias Macus.{Configuration, Incus, Store}
  alias Macus.Access.{Members, Project, Projects, Requests, Source}
  alias Macus.ExOS.{OwnerGrantsDelivery, SeedDelivery}
  alias Macus.Store.{ExOSAccess, ExOSBaselines, WorkloadRoutes}

  @interval 30_000
  # While something is under way. Without any progress it waits twice as long each time.
  @soon 1_000

  @typedoc "What an opening waits for: each of them has to have the project."
  @type side :: :incus | :certificate | :baseline | :exos

  @typedoc "Why Incus does not have it as it should be."
  @type problem :: {Incus.Project.step(), Incus.Project.reason()}

  @type opening :: %{
          project: Project.t(),
          waits_for: side() | nil,
          problem: problem() | nil
        }

  @doc "The process of a serving gateway, if it can deliver the list for the certificate."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(%Macus.Gateway{state: state}) do
    if Application.get_env(:macus, SeedDelivery, [])[:seed] do
      env = Application.get_env(:macus, __MODULE__, [])
      incus = {Macus.Live, :incus_client, ["macus:opening"]}
      [{__MODULE__, [state: state, incus: incus] ++ Keyword.take(env, [:interval_ms])}]
    else
      []
    end
  end

  @doc """
  Options: `:state`, `:incus` (`{module, function, args}` of a function that returns
  `{:ok, client}` for the owner's Incus), `:interval_ms` and `:soon_ms`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: name(Keyword.fetch!(opts, :state)))

  defp name(state), do: {:via, Registry, {Store.registry(), key(state)}}
  defp key(state), do: {__MODULE__, Configuration.gateway_dir(state)}

  @doc "Looks soon, because something changed. Does nothing without the process."
  @spec kick(Configuration.t()) :: :ok
  def kick(state), do: GenServer.cast(name(state), :look)

  # For the owner's commands.

  @doc """
  The name in Incus that the project of `address` has or would get, for the owner to
  agree to. A name that Incus has to be asked for needs the process.
  """
  @spec name(Configuration.t(), Source.t()) :: {:ok, String.t()} | {:error, :unavailable}
  def name(state, %Source{} = address) do
    project = Projects.of(address)

    if project && (project.current_state != "removed" or Projects.made?(project)) do
      {:ok, project.name}
    else
      with {:ok, client} <- client(state),
           {:ok, present} <- Incus.Project.present(client, project && project.id) do
        # Its earlier name is not final, so it is free again for this address alone.
        given = if project, do: Map.delete(Projects.given(), project.name), else: Projects.given()
        {:ok, Incus.Project.Name.choose(address, given, present)}
      end
    end
  end

  defp client(state) do
    with [{_pid, %{incus: incus}}] <- Registry.lookup(Store.registry(), key(state)),
         %{host: :ok} <- Incus.Access.Delivery.registered(state),
         {:ok, client} <- connect(incus) do
      {:ok, client}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp connect({module, function, args}), do: apply(module, function, args)

  @doc """
  The owner agrees to a request, as `Macus.Access.Requests.approve/5`. That opens the
  project, or lets the agent in.
  """
  @spec approve(Configuration.t(), non_neg_integer(), pos_integer(), pos_integer(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def approve(state, uid, id, revision, name),
    do: changed(state, Requests.approve(uid, id, revision, name))

  @doc "The owner opens a project without a request, as `Macus.Access.Projects.open/4`."
  @spec open(Configuration.t(), non_neg_integer(), Source.t(), String.t(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def open(state, uid, address, name, principal),
    do: changed(state, Projects.open(uid, address, name, principal))

  @doc "The owner lets another agent in, as `Macus.Access.Projects.admit/3`."
  @spec admit(Configuration.t(), non_neg_integer(), Projects.seen(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def admit(state, uid, seen, principal),
    do: changed(state, Projects.admit(uid, seen, principal))

  @doc "The owner takes an agent out, as `Macus.Access.Projects.dismiss/3`."
  @spec dismiss(Configuration.t(), non_neg_integer(), Projects.seen(), String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def dismiss(state, uid, seen, principal),
    do: changed(state, Projects.dismiss(uid, seen, principal))

  @doc "The owner closes a project or cancels its opening, as `Macus.Access.Projects.close/2`."
  @spec close(Configuration.t(), non_neg_integer(), Projects.seen()) ::
          {:ok, Project.t()} | {:error, term()}
  def close(state, uid, seen), do: changed(state, Projects.close(uid, seen))

  # It is in the store. If one of these is lost, the next look finds it there.
  defp changed(state, result) do
    with {:ok, _project} <- result do
      kick(state)
      Incus.Access.Delivery.kick(state)
      OwnerGrantsDelivery.kick(state)
      result
    end
  end

  @doc """
  What is not finished, oldest first: each project that Macus still opens, with what it
  waits for and what is wrong in Incus, and each one that ended because its name is not
  Macus's in Incus, until it is opened again. `waits_for` is nil until the process has
  looked.
  """
  @spec status(Configuration.t()) :: [opening()]
  def status(state) do
    found =
      case Registry.lookup(Store.registry(), key(state)) do
        [{_pid, %{found: found}}] -> found
        _ -> %{}
      end

    under_way =
      for %{id: id} = project <- Projects.opening() do
        {waits_for, problem} = Map.get(found, id, {nil, nil})
        %{project: project, waits_for: waits_for, problem: problem}
      end

    foreign =
      for project <- Projects.cancelled(:foreign),
          do: %{project: project, waits_for: nil, problem: {:project, :foreign}}

    Enum.sort_by(under_way ++ foreign, & &1.project.id)
  end

  # The process.

  @impl true
  def init(opts) do
    state = %{
      state: Keyword.fetch!(opts, :state),
      incus: Keyword.fetch!(opts, :incus),
      interval: Keyword.get(opts, :interval_ms, @interval),
      soon: Keyword.get(opts, :soon_ms, @soon),
      # By the number of the project: what it waits for, and the problem.
      found: %{},
      # The number and revision of each cancelled one that is done.
      done: MapSet.new(),
      # Looks without any progress.
      quiet: 0,
      timer: nil
    }

    publish(state)
    {:ok, state, {:continue, :look}}
  end

  @impl true
  def handle_continue(:look, state), do: {:noreply, look(state)}

  @impl true
  def handle_cast(:look, state), do: {:noreply, look(%{state | quiet: 0})}

  @impl true
  def handle_info(:look, state), do: {:noreply, look(state)}
  # A late message of a connection that was given up.
  def handle_info(_message, state), do: {:noreply, state}

  defp look(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    {next, busy?} =
      case guarded(fn -> Store.run(state.state, fn -> go_on(state) end) end) do
        {%{} = next, busy?} -> {next, busy?}
        _ -> {state, true}
      end

    quiet = if {next.found, next.done} == {state.found, state.done}, do: state.quiet + 1, else: 0
    next = %{next | quiet: quiet}
    publish(next)
    %{next | timer: Process.send_after(self(), :look, delay(next, busy?))}
  end

  defp delay(state, false), do: state.interval

  defp delay(state, true),
    do: min(state.soon * Integer.pow(2, min(state.quiet, 10)), state.interval)

  # An exception could carry an address into a crash report.
  defp guarded(fun) do
    fun.()
  catch
    _, _ -> Logger.warning("Macus could not look after the agent projects, retrying")
  end

  defp publish(state) do
    Registry.update_value(Store.registry(), key(state.state), fn _ ->
      %{incus: state.incus, found: state.found}
    end)
  end

  defp go_on(state) do
    found =
      for project <- Projects.opening(), finding = opening(state, project), into: %{} do
        before = state.found[project.id]
        if finding != before, do: tell(state.state, finding)
        {project.id, finding}
      end

    {done, left} = Enum.split_with(Projects.cancelled(), &cleared?(state, &1))
    done = MapSet.new(done, &{&1.id, &1.revision})
    {%{state | found: found, done: done}, found != %{} or left != []}
  end

  # What `project` waits for, or nil once it is finished or cancelled.
  defp opening(state, project) do
    with {:error, _still_wanted} <- Projects.abandon(project, :no_access),
         {:ok, client} <- incus(state),
         :ok <- Incus.Project.make(client, project.id) do
      step(state.state, project)
    else
      {:ok, _cancelled} -> ended("no agent of it has access any more")
      {:error, :unavailable} -> {:incus, {:project, :unavailable}}
      # The owner cancelled it meanwhile.
      {:error, :not_opening} -> nil
      {:error, {:project, :foreign} = problem} -> foreign(project, problem)
      {:error, {:project, :other_number} = problem} -> foreign(project, problem)
      {:error, {_step, _reason} = problem} -> {:incus, problem}
    end
  end

  defp incus(state) do
    with %{host: :ok} <- Incus.Access.Delivery.registered(state.state),
         {:ok, client} <- connect(state.incus) do
      {:ok, client}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp foreign(project, problem) do
    case Projects.abandon(project, :foreign) do
      {:ok, _} -> ended("Incus has another project of its name")
      # Macus made it once, and somebody replaced it.
      {:error, _} -> {:incus, problem}
    end
  end

  defp ended(why) do
    Logger.warning("Macus stopped opening an agent project: #{why}")
    nil
  end

  defp step(_state, %{step: nil, id: id}), do: recorded(Projects.made(id), {:certificate, nil})

  defp step(state, %{step: step, name: name, id: id} = project) do
    cond do
      name not in Incus.Access.covered(state) ->
        {:certificate, nil}

      step == "made" ->
        recorded(Projects.covered(id), {:baseline, nil})

      not ExOSBaselines.in_force?(name) ->
        {:baseline, nil}

      WorkloadRoutes.current() == "exos" and not Members.confirmed?(project) ->
        {:exos, nil}

      true ->
        recorded(Projects.opened(id), nil)
    end
  end

  # If it was cancelled meanwhile, or also opened again, the next look starts with that.
  defp recorded({:ok, _project}, finding), do: finding
  defp recorded({:error, _changed}, _finding), do: nil

  # The process that an opening waits for now.
  defp tell(state, {:certificate, _}), do: Incus.Access.Delivery.kick(state)
  defp tell(state, {:baseline, _}), do: SeedDelivery.kick(state)
  defp tell(state, {:exos, _}), do: OwnerGrantsDelivery.kick(state)

  defp tell(_state, {:incus, {step, reason}}) do
    step = if is_tuple(step), do: :image, else: step
    reason = if is_tuple(reason), do: :changed, else: reason
    Logger.warning("Macus cannot make an agent project in Incus yet (#{step}: #{reason})")
  end

  # Whether nothing of a cancelled one is left to do.
  defp cleared?(state, %{id: id, revision: revision, name: name}) do
    cond do
      MapSet.member?(state.done, {id, revision}) ->
        true

      # The baseline has it as long as the owner grants in exOS can have it.
      ExOSBaselines.has?(name) or name in ExOSAccess.closing() ->
        false

      true ->
        with {:ok, client} <- incus(state),
             {:ok, _gone_or_kept} <- Incus.Project.unmake(client, id) do
          true
        else
          # The owner opens it again.
          {:error, :not_cancelled} -> true
          _ -> false
        end
    end
  end
end
