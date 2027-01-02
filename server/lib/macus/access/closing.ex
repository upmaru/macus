defmodule Macus.Access.Closing do
  @moduledoc """
  Closes projects to agents and says who has confirmed it.

  The owner's change is recorded at once (`Macus.Access.Projects`). After
  that two sides have to confirm it, and neither waits for the other:

    * `incus`: the certificate of exOS does not cover the project any more
      (`Macus.Incus.Access.Delivery`).
    * `exos`: no agent has a grant there any more
      (`Macus.ExOS.OwnerGrantsDelivery`).

  A project is closed only once no side is left. Both processes keep trying,
  whether somebody waits or not. Nothing here or there asks for the end of a
  running request, or stops, changes or deletes an instance.

  While the VM is off, Incus has nothing to confirm: after a start the
  certificate covers no project before the VM has the new list.

  Every function runs in the caller's `Macus.Store.run/2`.
  `config :macus, Macus.Access.Closing, wait_ms: ...` changes how long the
  owner's command waits.
  """

  alias Macus.{Configuration, Incus, Repo, Runtime}
  alias Macus.Access.{Grants, Opening, Projects}
  alias Macus.ExOS.OwnerGrantsDelivery
  alias Macus.Runtime.{Client, Response}
  alias Macus.Store.{ExOSAccess, WorkloadRoutes}

  @wait_ms 10_000
  @poll_ms 50
  @status_ms 2_000
  @sides ["incus", "exos"]

  @typedoc "A project that is not closed yet, and the sides that have not confirmed it."
  @type waiting :: %{required(String.t()) => String.t() | [String.t(), ...]}

  @doc """
  Makes `names` the projects of the owner (`Macus.Access.Projects.set/2`) and waits
  up to `:wait_ms` (10 seconds) for both sides. `closed` are the projects that
  this change or an earlier one closed and that are confirmed now. `closing` is
  what is still outstanding, as in `waiting/2`. `projects` are those that are open
  at the same moment, which another command can have changed during the wait.

  On the direct route `closed` is empty. Agents reach every project there without
  exOS, so the owner must not read that one is closed to them.
  """
  @spec change(Configuration.t(), non_neg_integer(), term(), keyword()) ::
          {:ok, %{projects: [String.t()], closed: [String.t()], closing: [waiting()]}}
          | {:error, term()}
  def change(state, uid, names, opts \\ []) do
    before = Projects.list() ++ names(waiting(state, uid))

    with {:ok, _projects} <- Projects.set(uid, names) do
      {projects, closing} = state |> settle(uid, wait_ms(opts)) |> present()
      {:ok, %{projects: projects, closed: closed(before, projects, closing), closing: closing}}
    end
  end

  @doc """
  Closes the one project that the owner saw (`Macus.Access.Projects.close/2`), made by
  Macus or by the owner, and waits as `change/4` does. `closing` is what is still
  outstanding of this project. On the route `direct` agents still reach it without
  exOS.

  `cancelled` is true if Macus was still opening it. Then `Macus.Access.Opening` takes
  the project out of Incus, if only what Macus made is in it. That comes after both
  sides, so it can be there after this returns.
  """
  @spec close(Configuration.t(), non_neg_integer(), Projects.seen(), keyword()) ::
          {:ok,
           %{
             project: String.t(),
             cancelled: boolean(),
             closing: [waiting()],
             route: String.t()
           }}
          | {:error, term()}
  def close(state, uid, seen, opts \\ []) do
    with {:ok, {name, cancelled?}} <- closed!(uid, seen) do
      if cancelled?, do: Opening.kick(state)
      {_projects, closing} = state |> settle(uid, wait_ms(opts)) |> present()
      closing = Enum.filter(closing, &(&1["project"] == name))
      route = WorkloadRoutes.current()
      {:ok, %{project: name, cancelled: cancelled?, closing: closing, route: route}}
    end
  end

  # The opening can end while the owner decides, and that does not change the revision.
  # So the event of this change says which of the two it was.
  defp closed!(uid, {id, _revision} = seen) do
    Repo.transaction(fn ->
      case Projects.close(uid, seen) do
        {:ok, %{name: name}} -> {name, Enum.any?(Projects.cancelled(), &(&1.id == id))}
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp wait_ms(opts) do
    env = Application.get_env(:macus, __MODULE__, [])
    opts[:wait_ms] || env[:wait_ms] || @wait_ms
  end

  defp closed(before, projects, closing) do
    if WorkloadRoutes.current() == "exos",
      do: Enum.sort(Enum.uniq(before) -- (projects ++ names(closing))),
      else: []
  end

  @doc "The projects that the owner closed and that not every side has confirmed, by name."
  @spec waiting(Configuration.t(), non_neg_integer()) :: [waiting()]
  def waiting(state, uid), do: state |> show(uid) |> elem(1)

  @doc "The projects that agents may use, and with them what `waiting/2` returns."
  @spec show(Configuration.t(), non_neg_integer()) :: {[String.t()], [waiting()]}
  def show(state, uid) do
    off? = ExOSAccess.closing() != [] and off?(state, uid)
    present(if off?, do: ["exos"], else: @sides)
  end

  # Both of one moment, so no project is open and closing.
  defp present(sides) do
    {:ok, present} = Repo.transaction(fn -> {Projects.list(), outstanding(sides)} end)
    present
  end

  # Returns the sides that have to confirm.
  defp settle(state, uid, wait_ms) do
    if outstanding(@sides) == [] do
      @sides
    else
      Incus.Access.Delivery.kick(state)
      OwnerGrantsDelivery.kick(state)
      # While the VM is off, exOS cannot answer either.
      if off?(state, uid), do: ["exos"], else: poll(now() + wait_ms)
    end
  end

  defp poll(deadline) do
    if outstanding(@sides) == [] or now() >= deadline do
      @sides
    else
      Process.sleep(@poll_ms)
      poll(deadline)
    end
  end

  defp outstanding(sides) do
    open = for side <- sides, name <- closing(side), do: {name, side}

    open
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort()
    |> Enum.map(fn {name, sides} -> %{"project" => name, "waiting_for" => sides} end)
  end

  defp closing("incus"), do: ExOSAccess.closing()
  defp closing("exos"), do: Grants.closing()

  defp names(waiting), do: Enum.map(waiting, & &1["project"])

  # Only what the daemon says itself. No answer is no proof that the VM is off.
  defp off?(state, uid) do
    with {:ok, client} <- Client.new(state, uid),
         {:ok, %Response{status: 200, body: body}} <-
           Runtime.status(client, timeout_ms: @status_ms),
         {:ok, %{"state" => runtime}} <- Jason.decode(body) do
      runtime in ["absent", "stopped"]
    else
      _ -> false
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
