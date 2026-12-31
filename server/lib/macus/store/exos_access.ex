defmodule Macus.Store.ExOSAccess do
  @moduledoc """
  What exOS may use in Incus, as records: the lists of projects
  (`Macus.Store.ProjectList`), the certificates that the VM named
  (`Macus.Store.ExOSCertificate`), and the owner's requests for another one
  while the VM has named none (`Macus.Store.ExOSReplacement`).

  The projects that the owner named for agents (`Macus.Store.AgentProjects`)
  are the only source of a list. `next/1` compares them and the certificates
  with the full report of the VM, and returns the list that the VM should have.

    * `revision` rises when the projects, the generation or the revoked
      certificates change, and only then. A start of the VM is no change: the
      same list is signed for that start and sent again, without a new record.
      If the VM knows a higher number, for example because this store is new,
      the next list goes on above it.
    * `generation` rises only after `replace/2`. A higher one in the VM is
      taken over, so that a new store replaces no certificate without need.
    * `revoked` has each earlier certificate that the VM named, at most the
      newest 64, and never the present one.

  ## Another certificate while the VM names none

  A damaged state in the VM ends only with a list of a higher generation than
  that of each certificate there. If the store is new, Macus does not know that
  one, and the VM does not report it. So such a request takes the time in Unix
  seconds as its generation, which is above every number that was counted up.

  If nothing in the VM says a generation, exOS takes that of the first list
  after its start as the one to exceed. So a request waits until the present
  list is in force, and only then a list with the higher generation follows.
  If the VM restarts between the two, the owner can ask once more.

  The same way is open while the VM has not named the certificate that the owner
  asked for. If its files were damaged before Macus saw it, the present list asks
  for its generation and not for a higher one, so nothing would end that. A
  further request of the owner does, if the report says so (`replace/2`).

  Nothing here is sent or signed, and no record or event has a key. Every
  function runs against the repo the caller selected with `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo

  alias Macus.Store.{
    Actor,
    AgentProjects,
    ExOSCertificate,
    ExOSReplacement,
    Governed,
    ProjectList
  }

  @most_revoked 64
  @highest 9_007_199_254_740_991
  # The last moment of the year 9999, in Unix milliseconds.
  @latest 253_402_300_799_999

  @counts ["sent", "confirmed", "altered"]
  @in_use ["current", "replacing"]

  @doc """
  Records what `report` says and returns the list that the VM should have now,
  with whether it is in force there already. A list that is not has to be
  signed for the report's `start` and sent.

  `report` is the decoded full report of the VM. One without a `start` is no
  basis for a list, such as `absent` or `unavailable`. That one, and one with a
  value that exOS never writes, changes nothing.
  """
  @spec next(term()) ::
          {:ok, %{list: ProjectList.t(), in_force: boolean()}} | {:error, :no_report | term()}
  def next(report) do
    with {:ok, report} <- read(report) do
      Repo.transaction(fn ->
        system = Actor.system() || Repo.rollback(:no_system_actor)
        certificate!(report.certificate, system)
        requested!(replacement(), report, system)
        answer!(list(), report, system)
        list = wanted!(report, system)
        %{list: list, in_force: in_force?(list, report)}
      end)
    end
  end

  @doc "The list that counts, or nil before the first one."
  @spec list() :: ProjectList.t() | nil
  def list, do: Repo.one(from l in ProjectList, where: l.current_state in @counts)

  @doc "The projects Macus named in this revision, including a list since superseded."
  @spec projects_at(term()) :: [String.t()]
  def projects_at(revision) when revision in 1..(@highest - 1)//1 do
    Repo.one(from l in ProjectList, where: l.revision == ^revision, select: l.projects) || []
  end

  def projects_at(_revision), do: []

  @doc "The certificate that the VM uses, or nil if it has not named one."
  @spec certificate() :: ExOSCertificate.t() | nil
  def certificate, do: Repo.one(from c in ExOSCertificate, where: c.current_state in @in_use)

  @doc "The owner's open request while the VM names no certificate, or nil."
  @spec replacement() :: ExOSReplacement.t() | nil
  def replacement,
    do: Repo.one(from r in ExOSReplacement, where: r.current_state in ["asked", "sent"])

  @doc """
  The projects that the owner closed and the certificate may still cover,
  sorted. Those are the ones in the last list that the VM confirmed and in each
  later one, which it can have without Macus knowing.
  """
  @spec closing() :: [String.t()]
  def closing do
    confirmed =
      from e in ProjectList.Event,
        join: l in assoc(e, :project_list),
        where: e.name == "confirm",
        select: max(l.revision)

    since = Repo.one(confirmed) || 0
    lists = Repo.all(from l in ProjectList, where: l.revision >= ^since, select: l.projects)
    lists |> Enum.concat() |> Enum.uniq() |> Kernel.--(AgentProjects.list()) |> Enum.sort()
  end

  @doc """
  When the VM made the certificate that it uses without the owner asking for it,
  or nil. It does so after it lost the earlier one.
  """
  @spec made_alone() :: DateTime.t() | nil
  def made_alone do
    with %{current_state: "current", id: id} <- certificate(),
         %{name: "name"} = named <-
           Repo.one(
             from e in ExOSCertificate.Event,
               where: e.exos_certificate_id == ^id,
               order_by: [desc: e.id],
               limit: 1
           ),
         "lose" <-
           Repo.one(
             from e in ExOSCertificate.Event,
               where: e.id < ^named.id,
               order_by: [desc: e.id],
               limit: 1,
               select: e.name
           ) do
      named.inserted_at
    else
      _ -> nil
    end
  end

  @doc """
  Whether the owner asked for another certificate and that is not done: the VM
  has not named it yet, or the old one is still to be removed (`removing?/0`).
  """
  @spec replacing?() :: boolean()
  def replacing?,
    do:
      match?(%{current_state: "replacing"}, certificate()) or replacement() != nil or removing?()

  @doc """
  Whether Incus can still have a certificate that the owner replaced. The VM names
  the new one as soon as it has made its files. The list after that revokes the
  old one, and only once Incus has that list is the old one gone.
  """
  @spec removing?() :: boolean()
  def removing? do
    # A backup may have brought a previously revoked certificate back into use.
    # Only a later list can prove removal. A missing revision compares as NULL,
    # so it can never stand in for an explicit zero before the first list.
    removed =
      from e in ProjectList.Event,
        join: l in assoc(e, :project_list),
        where: e.name == "confirm",
        where:
          l.revision >
            json_extract_path(parent_as(:ended).metadata, ["parameters", "after_revision"]),
        where: parent_as(:certificate).fingerprint in l.revoked

    Repo.exists?(
      from e in ExOSCertificate.Event,
        as: :ended,
        join: c in assoc(e, :exos_certificate),
        as: :certificate,
        where: e.name in ["confirm", "restore"] and not exists(subquery(removed))
    )
  end

  @doc """
  Records that the owner of `uid` wants another certificate. The next list asks
  for it. While one is outstanding, this changes nothing, with two exceptions
  in which nothing works that a second replacement could interrupt:

    * The VM has named no certificate, and a list was made for the request.
    * `report`, the present full report of the VM, says that its files are
      damaged although the list that asks for the new certificate is in force.

  Returns the certificate, now `replacing`, or the request
  (`Macus.Store.ExOSReplacement`) that raises the generation.
  """
  @spec replace(non_neg_integer(), term()) ::
          {:ok, ExOSCertificate.t() | ExOSReplacement.t()} | {:error, :no_owner_actor | term()}
  def replace(uid, report \\ nil) do
    Repo.transaction(fn ->
      owner = Actor.owner(uid) || Repo.rollback(:no_owner_actor)

      case certificate() do
        %{current_state: "current"} = present ->
          if removing?(), do: present, else: move!(present, owner, "replace")

        %{current_state: "replacing"} = present ->
          if damaged_since?(present, report), do: again!(replacement(), owner), else: present

        nil ->
          again!(replacement(), owner)
      end
    end)
  end

  # Whether the VM took the list for the certificate that follows `replaced`, and
  # has only damaged files.
  defp damaged_since?(replaced, report) do
    with {:ok, %{state: "refused", reason: "state_damaged", certificate: nil} = report} <-
           read(report),
         %{} = list <- list() do
      list.generation > replaced.generation and in_force?(list, report)
    else
      _ -> false
    end
  end

  defp again!(nil, owner), do: ask!(owner)
  defp again!(%{current_state: "sent"} = sent, owner), do: move!(sent, owner, "ask")
  defp again!(asked, _owner), do: asked

  defp ask!(owner) do
    request = Repo.insert!(%ExOSReplacement{})
    {:ok, _} = Governed.created(ExOSReplacement.Event, request, owner, "ask")
    request
  end

  # The certificates.

  defp certificate!(nil, _system), do: :ok

  defp certificate!(named, system) do
    present = certificate()

    unless present && present.fingerprint == named.fingerprint do
      known = Repo.get_by(ExOSCertificate, fingerprint: named.fingerprint)
      if present, do: end_certificate!(present, system)
      named!(known, named, system)
    end

    :ok
  end

  defp end_certificate!(%{current_state: "current"} = present, system),
    do: move!(present, system, "lose")

  defp end_certificate!(%{current_state: "replacing"} = present, system),
    do: revoke!(present, system, "confirm")

  defp revoke!(certificate, system, event) do
    after_revision = if last = list(), do: last.revision, else: 0
    move!(certificate, system, event, %{}, parameters: %{after_revision: after_revision})
  end

  defp named!(nil, named, system) do
    certificate = Repo.insert!(struct!(ExOSCertificate, named))
    {:ok, _} = Governed.created(ExOSCertificate.Event, certificate, system, "name")
  end

  defp named!(%{current_state: "gone"} = known, _named, system),
    do: move!(known, system, "return")

  # A backup can restore the Incus trust entry too. Keep the owner's decision
  # and generation, but require a fresh removal and count this use among the
  # newest 64. Repeated reports of the same return are one observation.
  defp named!(%{current_state: "replaced"} = known, _named, system) do
    last =
      Repo.one(
        from e in ExOSCertificate.Event,
          order_by: [desc: e.id],
          limit: 1,
          select: {e.exos_certificate_id, e.name}
      )

    # A report without a certificate can have put it back on the revocation
    # list without another certificate event.
    latest = list()

    if last != {known.id, "restore"} or (latest != nil and known.fingerprint in latest.revoked),
      do: revoke!(known, system, "restore")
  end

  # A request ends when the VM names a certificate. If that is not the one that
  # was asked for, for example because the VM was only off, it is the one that
  # the owner wants to be rid of.
  defp requested!(nil, _report, _system), do: :ok
  defp requested!(_request, %{certificate: nil}, _system), do: :ok

  defp requested!(request, _report, system) do
    case certificate() do
      %{current_state: "current", generation: generation} = present
      when request.generation == nil or generation < request.generation ->
        move!(present, asked_by(request), "replace")

      _ ->
        :ok
    end

    move!(request, system, "confirm")
  end

  defp asked_by(request) do
    Repo.one!(
      from e in ExOSReplacement.Event,
        join: a in assoc(e, :actor),
        where: e.exos_replacement_id == ^request.id and e.name == "ask",
        order_by: [desc: e.id],
        limit: 1,
        select: a
    )
  end

  # The answer to the last list.

  defp answer!(nil, _report, _system), do: :ok

  defp answer!(list, report, system) do
    list =
      if applied?(list, report) and not kept?(report), do: confirmed!(list, system), else: list

    corrected!(list, report, system)
  end

  defp confirmed!(%{current_state: "sent"} = list, system), do: move!(list, system, "confirm")
  defp confirmed!(list, _system), do: list

  # The VM names its last correction in each report until there is a later one.
  defp corrected!(%{current_state: "confirmed"} = list, %{corrected: %{at: at}} = report, system) do
    if in_force?(list, report) and
         not Repo.exists?(from l in ProjectList, where: l.corrected_at == ^at) do
      parameters = %{kind: report.corrected.kind, corrected_at: DateTime.to_iso8601(at)}

      list
      |> move!(system, "alter", %{corrected_at: at}, parameters: parameters)
      |> restored!(report, system)
    end

    :ok
  end

  defp corrected!(list, report, system), do: restored!(list, report, system)

  defp restored!(%{current_state: "altered"} = list, %{state: "ready"} = report, system) do
    if in_force?(list, report), do: move!(list, system, "confirm")
    :ok
  end

  defp restored!(_list, _report, _system), do: :ok

  # The list that the VM should have.

  defp wanted!(report, system) do
    last = list()
    present = certificate()
    generation = generation(last, report)

    wanted = %{
      projects: AgentProjects.list(),
      generation: asked!(replacement(), generation, last, report, system),
      revoked: revoked(present, report)
    }

    if last && report.revision <= last.revision && Map.take(last, Map.keys(wanted)) == wanted do
      last
    else
      if last, do: move!(last, system, "supersede")
      number = max(report.revision, if(last, do: last.revision, else: 0)) + 1
      list = Repo.insert!(struct!(ProjectList, Map.put(wanted, :revision, number)))
      {:ok, _} = Governed.created(ProjectList.Event, list, system, "send")
      list
    end
  end

  # The moduledoc says why a request waits for the present list, and why it
  # takes the time.
  defp asked!(%{current_state: "asked"} = request, generation, %{} = last, report, system) do
    if in_force?(last, report) do
      generation = max(System.os_time(:second), generation + 1)
      parameters = %{generation: generation}
      move!(request, system, "send", %{generation: generation}, parameters: parameters)
      generation
    else
      generation
    end
  end

  defp asked!(_request, generation, _last, _report, _system), do: generation

  # Above each certificate that the owner replaced, also if the VM named an
  # older one of the same generation before it learned of that.
  defp generation(last, report) do
    replaced =
      Repo.aggregate(
        from(c in ExOSCertificate, where: c.current_state in ["replacing", "replaced"]),
        :max,
        :generation
      )

    Enum.max([(replaced || 0) + 1, report.generation, if(last, do: last.generation, else: 1)])
  end

  # The present one is the one that the report names, also if it was replaced
  # and a restored backup brought it back. After a reset the report names none.
  defp revoked(present, report) do
    fingerprint = (report.certificate || present || %{fingerprint: ""}).fingerprint

    # A restored certificate may have the oldest row but the newest use.
    Repo.all(
      from e in ExOSCertificate.Event,
        join: c in assoc(e, :exos_certificate),
        where: c.fingerprint != ^fingerprint,
        group_by: c.fingerprint,
        order_by: [desc: max(e.id)],
        limit: @most_revoked,
        select: c.fingerprint
    )
    |> Enum.sort()
  end

  # The VM has the list and keeps trying, so nothing has to be sent.
  defp in_force?(list, report),
    do: report.state != "waiting" and report.revision == list.revision

  # Incus has it too. The VM names the number of a new list before it has asked
  # Incus, and answers after a while even if Incus does not. The reason is then
  # `incus_unavailable` or the one of the list before, and the projects are still
  # those of the list before.
  defp applied?(list, report) do
    in_force?(list, report) and report.reason != "incus_unavailable" and
      is_list(report.projects) and report.projects -- list.projects == []
  end

  # With a problem of the listener, the certificate that the owner replaced keeps
  # its projects until Incus has removed it. The reason can be the one of the list
  # before, so it does not say that this is done.
  defp kept?(report),
    do: report.reason in ["listener_unavailable", "listener_conflict"] and removing?()

  defp move!(record, actor, event, fields \\ %{}, opts \\ []) do
    {:ok, record} = Governed.transition(record, actor, event, fields, opts)
    record
  end

  # The report. Only values that are checked here reach a record.

  defp read(%{"state" => state, "start" => start} = report)
       when state in ["waiting", "ready", "refused"] and is_binary(start) do
    with true <- Regex.match?(~r/\A[0-9a-f]{32}\z/, start),
         {:ok, revision} <- number(report["revision"]),
         {:ok, generation} <- number(report["generation"]),
         {:ok, certificate} <- certificate(report["certificate"]),
         {:ok, corrected} <- corrected(report["corrected"]) do
      {:ok,
       %{
         state: state,
         reason: report["reason"],
         # Only compared, and never kept.
         projects: report["projects"],
         revision: revision,
         generation: generation,
         certificate: certificate,
         corrected: corrected
       }}
    else
      _ -> {:error, :no_report}
    end
  end

  defp read(_report), do: {:error, :no_report}

  # Zero for a number that the VM does not have.
  defp number(nil), do: {:ok, 0}
  defp number(value) when value in 1..(@highest - 1)//1, do: {:ok, value}
  defp number(_value), do: {:error, :no_report}

  defp certificate(nil), do: {:ok, nil}

  defp certificate(%{"fingerprint" => fingerprint, "generation" => generation} = named)
       when is_binary(fingerprint) and generation in 1..(@highest - 1)//1 do
    with true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, fingerprint),
         {:ok, not_after} <- time(named["not_after"]) do
      {:ok, %{fingerprint: fingerprint, generation: generation, not_after: not_after}}
    else
      _ -> {:error, :no_report}
    end
  end

  defp certificate(_named), do: {:error, :no_report}

  defp corrected(nil), do: {:ok, nil}

  defp corrected(%{"at" => at} = corrected) do
    with {:ok, at} <- time(at) do
      kind = if corrected["kind"] in ~w(projects name restricted), do: corrected["kind"]
      {:ok, %{at: at, kind: kind || "other"}}
    end
  end

  defp corrected(_corrected), do: {:error, :no_report}

  defp time(value) when value in 0..@latest//1,
    do: {:ok, value |> Kernel.*(1000) |> DateTime.from_unix!(:microsecond)}

  defp time(_value), do: {:error, :no_report}
end
