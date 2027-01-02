defmodule Macus.Incus.Access do
  @moduledoc """
  What the owner is told about the access of exOS to Incus, and the replacement
  of its certificate.

  Everything comes from the full report of the VM, asked for at that moment on
  the daemon's private route, and from the store (`Macus.Store.ExOSAccess`).
  Agents never get any of it. Their only sign is that a project is `working` for
  them or not, and that too is told to the owner (`limit/2`).

  All of this exists only with `Macus.Incus.Access.Delivery`, which gives exOS
  the access. Without it there is nothing to show, and nothing can be
  replaced.

  ## What is shown

  `show/1` has the state in one word: `ready`, `waiting`, `refused`, `absent` or
  `unavailable` from the VM, or `off` while the runtime does not run. `problems`
  are what the owner has to know or do, and `notes` the rest. Each has a `code`
  and a `message`. A project or a reason that the VM sends reaches them only if
  Macus knows it, and never another text of the VM.

  A VM that waits for the list, or whose program does not answer, is a problem
  only after a minute. Every start of the VM is like that for a moment.

  A project that Macus has made and still opens is a problem as long as the certificate
  does not cover it. It is never in `projects` or in the note that exOS can use Incus.
  """

  alias Macus.{Configuration, Incus, Runtime, Store}
  alias Macus.Access.Projects
  alias Macus.ExOS.{Identity, OwnerGrantsDelivery}
  alias Macus.Runtime.{Client, Response}
  alias Macus.Store.ExOSAccess

  @wait_ms 60_000
  @poll_ms 100
  # The owner's commands wait 10 seconds.
  @shown_ms 3_000
  @patience_ms 60_000
  @soon_days 90
  @new_days 30
  @latest 253_402_300_799_999

  @replace "Run macus exos incus-certificate replace."

  @typedoc """
  What the VM says: its full report, or why there is none. `:off` means that the
  runtime does not run, as the daemon says itself.
  """
  @type read :: {:ok, map()} | :absent | :off | :unavailable | :other_host | :host_unverified

  @type entry :: %{required(String.t()) => String.t()}

  @doc "Asks for the full report over `client`. An earlier one is never given out."
  @spec read(Client.t(), pos_integer()) :: read()
  def read(client, timeout_ms) do
    with {:ok, %Response{status: 200, body: body}} <-
           Runtime.exos_incus_access(client, timeout_ms: timeout_ms),
         {:ok, %{"state" => word} = report} when is_binary(word) <- Jason.decode(body) do
      case word do
        "absent" -> :absent
        word when word in ["unavailable", "unknown"] -> :unavailable
        _ -> {:ok, report}
      end
    else
      _ -> if Runtime.stopped?(client, timeout_ms), do: :off, else: :unavailable
    end
  end

  # A new delivery process may have registered for the same socket while we
  # waited. Neither the old report nor its runtime status belongs to that check.
  defp checked(_state, %{host: :other_host}), do: :other_host

  defp checked(state, %{pid: pid, host: host, client: client, verification: verification}) do
    result =
      case host do
        :ok -> read(client, @shown_ms)
        # A stopped runtime allows a local request without asking the guest.
        :not_ready -> if Runtime.stopped?(client, @shown_ms), do: :off, else: :host_unverified
      end

    case Incus.Access.Delivery.registered(state) do
      %{pid: ^pid, host: ^host, verification: ^verification} -> result
      %{host: :other_host} -> :other_host
      _ -> :host_unverified
    end
  end

  @doc "A host problem for the owner, without using any part of a guest report."
  def host_problem(:other_host) do
    {code, message} = Identity.describe(:other_host)
    entry(code, message)
  end

  def host_problem(:host_unverified) do
    entry(
      "host_unverified",
      "Macus has not verified the host of the data disk yet. Check the runtime with macus doctor before replacing the certificate."
    )
  end

  @doc """
  What the owner sees, or nil if this Macus gives exOS no access to Incus. Runs
  in the caller's `Macus.Store.run/2`.
  """
  @spec show(Configuration.t()) :: map() | nil
  def show(state) do
    with %{seen: seen} = delivery <- Incus.Access.Delivery.registered(state) do
      read = checked(state, delivery)
      report = report(read)
      projects = Projects.list()
      made = Projects.list(:certificate)
      opening = made -- projects
      expires_at = expires_at(report)
      covered = in_force(report, projects)

      %{
        "state" => word(read),
        "reason" => reason(report),
        "projects" => covered,
        "skipped" => skipped(report, made),
        "certificate" => certificate(report, expires_at),
        "replacement_outstanding" => ExOSAccess.replacing?(),
        "problems" => problems(read, seen, {projects, opening}, expires_at),
        "notes" => notes(read, covered, made)
      }
    end
  end

  defp report({:ok, report}), do: report
  defp report(_read), do: %{}

  defp word({:ok, %{"state" => word}}) when word in ["ready", "waiting", "refused"], do: word
  defp word({:ok, _report}), do: "unavailable"
  defp word(problem) when problem in [:other_host, :host_unverified], do: "unavailable"
  defp word(other), do: to_string(other)

  @reasons ~w(state_damaged not_valid entry_removed entry_exchanged listener_conflict
              listener_unavailable incus_unavailable no_authority)

  defp reason(%{"reason" => reason}) when reason in @reasons, do: reason
  defp reason(%{"reason" => _}), do: "other"
  defp reason(_report), do: nil

  # A later list can still be on its way. Count a project that remains open
  # only if Macus named it on the list the VM has, and the VM did not skip it.
  defp in_force(%{"projects" => names, "revision" => revision} = report, projects)
       when is_list(names) do
    listed = ExOSAccess.projects_at(revision)
    left_out = for %{"project" => name} <- skipped(report, projects), do: name
    Enum.filter(projects, &(&1 in listed and &1 in names and &1 not in left_out))
  end

  defp in_force(_report, _projects), do: []

  defp skipped(%{"skipped" => skipped}, projects) when is_list(skipped) do
    for %{"project" => name, "reason" => reason} <- skipped, name in projects do
      reason = if reason in ["missing", "unrestricted"], do: reason, else: "other"
      %{"project" => name, "reason" => reason}
    end
  end

  defp skipped(_report, _projects), do: []

  defp certificate(%{"certificate" => %{"fingerprint" => fingerprint}}, %DateTime{} = expires_at) do
    if is_binary(fingerprint) and Regex.match?(~r/\A[0-9a-f]{64}\z/, fingerprint),
      do: %{"fingerprint" => fingerprint, "expires_at" => DateTime.to_iso8601(expires_at)}
  end

  defp certificate(_report, _expires_at), do: nil

  defp expires_at(%{"certificate" => %{"not_after" => at}}), do: time(at)
  defp expires_at(_report), do: nil

  # What is wrong.

  defp problems(problem, _seen, _projects, _expires_at)
       when problem in [:other_host, :host_unverified], do: [host_problem(problem)]

  defp problems(read, seen, {projects, opening}, expires_at) do
    report = report(read)

    [
      state(word(read), reason(report), seen),
      for(entry <- skipped(report, projects), do: left_out(entry)),
      opening(read, opening),
      ending(reason(report), expires_at),
      if(ExOSAccess.replacing?(), do: outstanding(word(read)), else: []),
      corrected(report)
    ]
    |> List.flatten()
  end

  defp state("waiting", _reason, seen) do
    if longer?(seen, "waiting"),
      do: [
        entry(
          "waiting",
          "exOS can use no project yet, because Macus has not sent your list. Check with macus services inspect that Macus's server runs."
        )
      ],
      else: []
  end

  defp state("unavailable", _reason, seen) do
    if longer?(seen, "unavailable"),
      do: [
        entry(
          "unavailable",
          "exOS cannot use Incus: its program in the VM does not answer. Run macus runtime restart."
        )
      ],
      else: []
  end

  defp state("absent", _reason, _seen),
    do: [
      entry(
        "absent",
        "This appliance does not let exOS use Incus. Run macus runtime upgrade."
      )
    ]

  defp state("refused", reason, _seen) do
    reason = reason || "other"
    [entry(reason, "exOS cannot use Incus: " <> refused(reason))]
  end

  defp state(_word, _reason, _seen), do: []

  defp refused("state_damaged"), do: "its certificate is damaged. " <> @replace
  defp refused("entry_removed"), do: "its certificate was removed from Incus. " <> @replace

  defp refused("entry_exchanged") do
    "its certificate was exchanged in Incus. Only an administrator of Incus or a holder of the old key can do that, so somebody inside the VM may have that key. " <>
      @replace
  end

  defp refused("not_valid"),
    do: "its certificate has expired, or the clock of the VM is wrong. " <> @replace

  defp refused("listener_conflict") do
    "Incus has a network address that Macus did not set. Remove it with incus config unset core.https_address in your own Incus client, then run macus runtime restart."
  end

  defp refused("listener_unavailable") do
    "Incus does not answer on its address in the VM, or another program uses it. Stop publishing port 18443, then run macus runtime restart."
  end

  defp refused("incus_unavailable"),
    do: "Incus does not answer. If this stays, run macus runtime restart."

  defp refused("no_authority"),
    do: "the VM does not have Macus's key. If this stays, run macus runtime restart."

  defp refused("other"),
    do: "the VM gives a reason that this version of Macus does not know. Update Macus."

  defp left_out(%{"project" => name, "reason" => reason}) do
    message =
      case reason do
        "missing" ->
          "exOS cannot use #{name}: there is no such project. Make a restricted project with this name, or close it with macus mcp project close #{name}."

        "unrestricted" ->
          "exOS cannot use #{name}: it is not restricted. Set restricted=true for the project, or close it with macus mcp project close #{name}."

        "other" ->
          "exOS cannot use #{name}, for a reason that this version of Macus does not know. Update Macus."
      end

    Map.merge(entry("project_" <> reason, message), %{"project" => name})
  end

  # What Macus still opens and the certificate does not cover. The words for the state say
  # it already if exOS cannot use Incus at all, and a stopped VM covers nothing.
  defp opening(read, opening) do
    report = report(read)
    left_out = Map.new(skipped(report, opening), &{&1["project"], &1["reason"]})
    word = word(read)

    for name <- opening -- in_force(report, opening),
        word in ["ready", "waiting", "unavailable"] do
      {code, why} =
        case {left_out[name], word} do
          {nil, "unavailable"} ->
            {"project_not_known", "It is not known whether exOS can use this project."}

          {nil, _word} ->
            {"project_opening", "exOS cannot use this project yet."}

          {"missing", _word} ->
            {"project_missing", "exOS cannot use it, because there is no such project in Incus."}

          {"unrestricted", _word} ->
            {"project_unrestricted", "exOS cannot use it, because it is not restricted."}

          {_other, _word} ->
            {"project_other",
             "exOS cannot use it, for a reason that this version of Macus does not know."}
        end

      message =
        "Macus is still opening #{name}. #{why} If this stays, run macus runtime restart, or cancel it with macus mcp project close #{name}."

      Map.merge(entry(code, message), %{"project" => name})
    end
  end

  # `not_valid` has said it already.
  defp ending("not_valid", _expires_at), do: []
  defp ending(_reason, nil), do: []

  defp ending(_reason, expires_at) do
    if DateTime.diff(expires_at, DateTime.utc_now(), :second) < @soon_days * 86_400,
      do: [
        entry(
          "expires_soon",
          "The certificate of exOS for Incus ends on #{date(expires_at)}. " <> @replace
        )
      ],
      else: []
  end

  # The VM can have named the new one while Incus has not confirmed the end of the
  # old one.
  defp outstanding(word) do
    message =
      case {ExOSAccess.removing?(), word} do
        {true, "off"} ->
          "Incus can still have the old certificate of exOS. It is removed after the next start of the runtime."

        {true, _word} ->
          "Incus can still have the old certificate of exOS. Macus keeps trying to remove it."

        {false, "off"} ->
          "The new certificate of exOS that you asked for is not there yet. It is made after the next start of the runtime."

        {false, _word} ->
          "The new certificate of exOS that you asked for is not there yet. Macus keeps trying."
      end

    [entry("replacement_outstanding", message)]
  end

  defp corrected(%{"corrected" => %{"at" => at}}) do
    case time(at) do
      nil ->
        []

      at ->
        [
          entry(
            "corrected",
            "Somebody changed the rights of exOS in Incus on #{date(at)}. They are back to your list."
          )
        ]
    end
  end

  defp corrected(_report), do: []

  # What is good to know.

  defp notes(problem, _usable, _projects) when problem in [:other_host, :host_unverified], do: []

  defp notes(read, usable, projects) do
    List.flatten([usable(read, usable, projects), made_alone(ExOSAccess.made_alone())])
  end

  defp usable({:ok, %{"state" => "ready", "projects" => []}}, [], []),
    do: [entry("ready", "exOS can use no project in Incus, because you have named none.")]

  defp usable({:ok, %{"state" => "ready"}}, [_ | _] = usable, _projects),
    do: [entry("ready", "exOS can use Incus in: #{Enum.join(usable, ", ")}.")]

  defp usable(_word, _usable, _projects), do: []

  defp made_alone(nil), do: []

  defp made_alone(at) do
    if DateTime.diff(DateTime.utc_now(), at, :second) < @new_days * 86_400,
      do: [
        entry(
          "new_certificate",
          "exOS has a new certificate for Incus since #{date(at)}, because the old one was missing."
        )
      ],
      else: []
  end

  defp entry(code, message), do: %{"code" => code, "message" => message}

  defp longer?({word, since}, word), do: now() - since >= @patience_ms
  defp longer?(_seen, _word), do: false

  defp date(at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  defp time(value) when value in 0..@latest//1, do: DateTime.from_unix!(value, :millisecond)
  defp time(_value), do: nil

  # What it means for agents.

  @doc """
  What the certificate allows in each agent project, also in one that Macus has made and
  still opens, in the words of `t:Macus.ExOS.OwnerGrantsDelivery.reach/0`.

    * `working`: the certificate covers it.
    * `waiting`: the VM does not have the present list yet.
    * `refused`: the VM left it out, or exOS cannot use Incus at all.
    * `unknown`: there is no report, it says nothing about the project, or Incus
      does not answer exOS.
  """
  @spec coverage(read()) :: %{String.t() => OwnerGrantsDelivery.reach()}
  def coverage(read) do
    projects = Projects.list(:certificate)
    report = report(read)
    covered = in_force(report, projects)
    left_out = for %{"project" => name} <- skipped(report, projects), do: name
    list = ExOSAccess.list()
    current? = list != nil and report["revision"] === list.revision

    Map.new(projects, fn name ->
      state =
        case {word(read), reason(report)} do
          {"ready", _} ->
            cond do
              name in left_out -> "refused"
              name in covered -> "working"
              current? and name in list.projects -> "unknown"
              true -> "waiting"
            end

          {"waiting", _} ->
            "waiting"

          {"refused", "incus_unavailable"} ->
            "unknown"

          {word, _} when word in ["refused", "absent"] ->
            "refused"

          _ ->
            "unknown"
        end

      {name, state}
    end)
  end

  # The first one that is true of a project counts.
  @worst ["refused", "unknown", "waiting", "working"]

  @doc """
  `view`, what exOS's policy allows, limited to what its certificate for Incus
  covers. An agent can do something only where both agree. A project of which the
  coverage is not known is never `working`.
  """
  @spec limit(OwnerGrantsDelivery.view(), Configuration.t()) :: OwnerGrantsDelivery.view()
  def limit(view, state) do
    coverage = coverage(present(state))

    reach = fn principal, access ->
      Map.new(view.reach.(principal, access), fn {name, state} ->
        {name, Enum.find(@worst, "unknown", &(&1 in [state, coverage[name] || "unknown"]))}
      end)
    end

    %{view | reach: reach}
  end

  @doc """
  The projects that the certificate covers at this moment, by a fresh report about the
  list that counts (`Macus.Store.ExOSAccess.list/0`). Also one that Macus still opens can
  be there. It is empty if anything about it is unclear.
  """
  @spec covered(Configuration.t()) :: [String.t()]
  def covered(state) do
    with {:ok, %{"state" => "ready", "revision" => revision} = report} <- present(state),
         %{revision: ^revision, projects: projects} <- ExOSAccess.list() do
      in_force(report, projects)
    else
      _ -> []
    end
  end

  defp present(state) do
    case Incus.Access.Delivery.registered(state) do
      %{} = delivery -> checked(state, delivery)
      nil -> :unavailable
    end
  end

  @doc """
  What the switch of agents to exOS still needs here: `:incus_connection` if this
  Macus gives exOS no access at all, and `:incus_access` until the certificate is
  in use and covers every agent project, also one that Macus still opens.
  """
  @spec missing(Configuration.t()) :: [:incus_connection | :incus_access]
  def missing(state) do
    case Incus.Access.Delivery.registered(state) do
      nil ->
        [:incus_connection]

      delivery ->
        read = checked(state, delivery)
        if Store.run(state, fn -> ready?(read) end) == true, do: [], else: [:incus_access]
    end
  end

  # A working subset is not enough to switch: an earlier list can still grant
  # access to a closed project. Compare the whole report before filtering it.
  defp ready?({:ok, %{"state" => "ready", "revision" => revision, "projects" => names} = report})
       when is_list(names) do
    projects = Projects.list(:certificate)

    match?(%{revision: ^revision, projects: ^projects}, ExOSAccess.list()) and
      Enum.sort(names) == projects and Map.get(report, "skipped", []) == []
  end

  defp ready?(_read), do: false

  # Another certificate.

  @doc """
  Replaces the certificate, as the owner of `uid`. Runs in the caller's
  `Macus.Store.run/2`, records the request first (`Macus.Store.ExOSAccess.replace/2`)
  and waits up to `:wait_ms` (a minute) until the VM has named another one and
  Incus does not have the old one any more.

  `replaced` says whether it has. Otherwise the replacement is outstanding, and
  Macus keeps trying. While the runtime is off (`off`) nothing is waited for.
  Without `confirmed`, nothing is changed.
  """
  @spec replace(Configuration.t(), non_neg_integer(), boolean(), keyword()) ::
          {:ok, %{replaced: boolean(), off: boolean()}} | {:error, term()}
  def replace(state, uid, confirmed, opts \\ [])

  def replace(state, uid, true, opts) do
    with %{} = delivery <-
           Incus.Access.Delivery.registered(state) || {:error, :no_incus_connection},
         read when read not in [:absent, :other_host, :host_unverified] <-
           checked(state, delivery),
         {:ok, _record} <- ExOSAccess.replace(uid, report(read)) do
      Incus.Access.Delivery.kick(state)

      if read == :off do
        {:ok, %{replaced: false, off: true}}
      else
        env = Application.get_env(:macus, __MODULE__, [])
        wait_ms = opts[:wait_ms] || env[:wait_ms] || @wait_ms
        {:ok, %{replaced: replaced?(now() + wait_ms), off: false}}
      end
    else
      :absent -> {:error, :no_incus_program}
      problem when problem in [:other_host, :host_unverified] -> {:error, problem}
      error -> error
    end
  end

  def replace(_state, _uid, _confirmed, _opts), do: {:error, :certificate_not_confirmed}

  @doc "The longest time that `replace/4` takes, in milliseconds."
  @spec longest() :: pos_integer()
  def longest, do: @wait_ms + 2 * @shown_ms

  # The store learns of a certificate only from the full report.
  defp replaced?(deadline) do
    cond do
      not ExOSAccess.replacing?() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(@poll_ms)
        replaced?(deadline)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
