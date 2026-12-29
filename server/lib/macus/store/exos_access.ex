defmodule Macus.Store.ExOSAccess do
  @moduledoc """
  What exOS may use in Incus, as records: the lists of projects
  (`Macus.Store.ProjectList`) and the certificates that the VM named
  (`Macus.Store.ExOSCertificate`).

  The projects that the owner named for agents (`Macus.Store.AgentProjects`)
  are the only source of a list. `next/1` compares them and the certificates
  with the full report of the VM, and returns the list that the VM should have.

    * `revision` rises when the projects, the generation or the revoked
      certificates change, and only then. A start of the VM is no change: the
      same list is signed for that start and sent again, without a new record.
      If the VM knows a higher number, for example because this store is new,
      the next list goes on above it.
    * `generation` rises only after `replace/1`. A higher one in the VM is
      taken over, so that a new store replaces no certificate without need.
    * `revoked` has each earlier certificate that the VM named, at most the
      newest 64, and never the present one.

  Nothing here is sent or signed, and no record or event has a key. Every
  function runs against the repo the caller selected with `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.{Actor, AgentProjects, ExOSCertificate, Governed, ProjectList}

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
        answer!(list(), report, system)
        list = wanted!(report, system)
        %{list: list, in_force: in_force?(list, report)}
      end)
    end
  end

  @doc "The list that counts, or nil before the first one."
  @spec list() :: ProjectList.t() | nil
  def list, do: Repo.one(from l in ProjectList, where: l.current_state in @counts)

  @doc "The certificate that the VM uses, or nil if it has not named one."
  @spec certificate() :: ExOSCertificate.t() | nil
  def certificate, do: Repo.one(from c in ExOSCertificate, where: c.current_state in @in_use)

  @doc """
  Records that the owner of `uid` wants another certificate. The next list asks
  for it. While one is outstanding, this changes nothing.
  """
  @spec replace(non_neg_integer()) ::
          {:ok, ExOSCertificate.t()} | {:error, :no_owner_actor | :no_certificate | term()}
  def replace(uid) do
    Repo.transaction(fn ->
      with %Actor{} = owner <- Actor.owner(uid) || {:error, :no_owner_actor},
           %ExOSCertificate{current_state: "current"} = present <-
             certificate() || {:error, :no_certificate},
           {:ok, replacing} <- Governed.transition(present, owner, "replace") do
        replacing
      else
        %ExOSCertificate{} = outstanding -> outstanding
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # The certificates.

  defp certificate!(nil, _system), do: :ok

  defp certificate!(named, system) do
    present = certificate()

    unless present && present.fingerprint == named.fingerprint do
      known = Repo.get_by(ExOSCertificate, fingerprint: named.fingerprint)
      if present, do: move!(present, system, ended(present))
      named!(known, named, system)
    end

    :ok
  end

  defp ended(%{current_state: "current"}), do: "lose"
  defp ended(%{current_state: "replacing"}), do: "confirm"

  defp named!(nil, named, system) do
    certificate = Repo.insert!(struct!(ExOSCertificate, named))
    {:ok, _} = Governed.created(ExOSCertificate.Event, certificate, system, "name")
  end

  defp named!(%{current_state: "gone"} = known, _named, system),
    do: move!(known, system, "return")

  # A restored backup. The next list asks for the present generation, so the VM
  # replaces it again.
  defp named!(%{current_state: "replaced"}, _named, _system), do: :ok

  # The answer to the last list.

  defp answer!(nil, _report, _system), do: :ok

  defp answer!(list, report, system) do
    list = if in_force?(list, report), do: confirmed!(list, system), else: list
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

    wanted = %{
      projects: AgentProjects.list(),
      generation: generation(last, report),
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

    Repo.all(
      from c in ExOSCertificate,
        where: c.fingerprint != ^fingerprint,
        order_by: [desc: c.id],
        limit: @most_revoked,
        select: c.fingerprint
    )
    |> Enum.sort()
  end

  defp in_force?(list, report),
    do: report.state != "waiting" and report.revision == list.revision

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
