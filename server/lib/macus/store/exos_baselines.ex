defmodule Macus.Store.ExOSBaselines do
  @moduledoc """
  The baselines that Macus made for exOS (`Macus.Store.ExOSBaseline`).

  The store is their only source: the agent projects
  (`Macus.Store.AgentProjects`), and the versions of images
  (`Macus.Store.AgentImageVersion`) that are `current` or `previous`. `next/3`
  makes the document (`Macus.ExOS.Baseline`) and compares it with the last one.

  ## The revision

  It rises when the content changes, and only then. The same content has the same
  revision and the same bytes. A new one is above every revision that is recorded
  here and the highest that exOS reports as used, and at least the present time
  in seconds. So it is right for a new store, after the clock went back, and after
  an older store was restored.

  A refused baseline does not count, so the same content gets a new revision
  after it. `reconcile/3` decides whether to try that.

  ## What the appliance has

  `reconcile/3` compares it with the store, records what became of the last
  baseline and says what to send. It believes exOS's report only if that is about
  this host and the exact bytes of the last baseline.

  | exOS says | |
  | --- | --- |
  | `active` | Nothing to do |
  | nothing about these bytes, or `policy_unavailable` | Waits. exOS tries by itself. A refused one stays refused, because the report goes whenever exOS stops |
  | `policy_older`, `policy_revision_conflict` | A revision above `highest_revision` |
  | the same, but its `highest_revision` is below this one | Stays refused |
  | another refusal | Stays refused until the content changes, the file is gone or exOS says something else |

  ## A changed baseline while agents use exOS

  **It is held back.** The document leaves a closed project out at once, and exOS
  then refuses every document of the owner that still names it. The order of more
  and less is task 2.4 of `deliver-exos-baseline`. Until then a changed baseline
  is sent only while agents have never used exOS: they are on the direct route,
  and Macus has never sent exOS any owner grants (`Macus.Store.PolicyChange`).
  The same content still goes to a new root, and gets a higher revision.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.ExOS.Baseline
  alias Macus.Repo

  alias Macus.Store.{
    Actor,
    AgentImageVersion,
    AgentProjects,
    ExOSBaseline,
    Governed,
    PolicyChange,
    WorkloadRoutes
  }

  @counts ["sent", "stored", "active"]
  @listed ["current", "previous"]
  @highest 9_007_199_254_740_991
  # A document that exOS took for an older one. A higher revision helps.
  @overtaken ["policy_older", "policy_revision_conflict"]
  # Any other reason is recorded as `unknown`, because it comes from the VM.
  @reasons @overtaken ++
             ~w(document_unreadable document_too_large policy_malformed
                policy_format_unsupported policy_wrong_mode policy_wrong_issuer
                policy_wrong_target policy_not_valid policy_host_unknown
                policy_settings_invalid)

  @typedoc "`sha256` of the file on the appliance or nil, and exOS's report as it came."
  @type found :: %{sha256: String.t() | nil, report: term()}

  @doc """
  The baseline that exOS should have now, with its exact bytes. `highest` is the
  `highest_revision` of exOS's report, or nil. If the last one has other content,
  or exOS used a higher revision, it is superseded and a new one is recorded as
  `sent`. An error changes nothing.
  """
  @spec next(Baseline.host(), Baseline.vm(), non_neg_integer() | nil) ::
          {:ok, %{baseline: ExOSBaseline.t(), bytes: binary()}}
          | {:error, :no_report | :no_system_actor | String.t()}
  def next(host, vm, highest \\ nil)
  def next(host, vm, nil), do: next(host, vm, 0)

  def next(host, vm, highest) when highest in 0..(@highest - 1)//1 do
    Repo.transaction(fn -> next!(values(host, vm), last(), highest, system!()) end)
  end

  def next(_host, _vm, _highest), do: {:error, :no_report}

  @doc """
  Records what `found` says about the last baseline, and gives the next step:

    * `:active`: exOS uses the baseline that it should have.
    * `:stored`: the appliance has it, and exOS has not said that it uses it.
    * `{:send, bytes}`: the appliance has to get these bytes. They are recorded.
    * `:held`: the baseline has changed, but may not be sent now.
    * `{:refused, reason}`: exOS does not take it, and nothing else is tried.

  Calling it again with the same answer records nothing more. An error changes
  nothing.
  """
  @spec reconcile(Baseline.host(), Baseline.vm(), found()) ::
          {:ok, :active | :stored | :held | {:send, binary()} | {:refused, String.t()}}
          | {:error, :no_system_actor | String.t()}
  def reconcile(host, vm, %{sha256: sha256, report: report}) do
    Repo.transaction(fn ->
      system = system!()
      values = values(host, vm)
      latest = latest()
      there? = latest != nil and "sha256:#{sha256}" == latest.digest
      report = report(report, host.host)
      said = if there?, do: said(report, latest)
      latest = if there?, do: record!(latest, said, system), else: latest
      same? = latest != nil and build!(values, latest.revision).digest == latest.digest

      cond do
        latest != nil and not same? and agents_use_exos?() ->
          :held

        same? and said == :active and latest.current_state == "active" ->
          :active

        same? and refused_for_good?(said, latest, report) ->
          said

        # Without a word from exOS an earlier refusal still holds.
        same? and there? and said == nil and latest.current_state == "refused" ->
          {:refused, reason(latest)}

        true ->
          # Made anew if exOS now refuses what it once took.
          if refusal?(said) and latest.current_state == "active",
            do: move!(latest, "supersede", elem(said, 1), system)

          %{baseline: baseline, bytes: bytes} = next!(values, last(), highest(report), system)
          if there? and baseline.id == latest.id, do: :stored, else: {:send, bytes}
      end
    end)
  end

  defp system!, do: Actor.system() || Repo.rollback(:no_system_actor)

  defp values(host, vm),
    do: %{host: host, vm: vm, projects: AgentProjects.list(), images: images()}

  defp latest, do: Repo.one(from b in ExOSBaseline, order_by: [desc: b.revision], limit: 1)

  defp agents_use_exos?,
    do: WorkloadRoutes.current() != "direct" or Repo.exists?(PolicyChange)

  # A report about another host or another kind of document says nothing here.
  defp report(
         %{
           "format" => "exos-policy-report/1",
           "mode" => "baseline",
           "target" => host,
           "document" => %{"state" => _, "sha256" => _, "reason" => _},
           "highest_revision" => highest
         } = report,
         host
       )
       when is_nil(highest) or highest in 0..(@highest - 1)//1,
       do: report

  defp report(_report, _host), do: nil

  defp highest(%{"highest_revision" => highest}) when is_integer(highest), do: highest
  defp highest(_report), do: 0

  # What exOS says about exactly the bytes of `baseline`, or nil.
  defp said(%{"document" => %{"sha256" => sha256} = document} = report, baseline)
       when is_binary(sha256) do
    if "sha256:" <> sha256 == baseline.digest, do: judged(document, report, baseline)
  end

  defp said(_report, _baseline), do: nil

  defp judged(%{"state" => "active"}, report, %{digest: digest}),
    do: if(match?(%{"digest" => ^digest}, report["active"]), do: :active)

  # exOS could not read or save at that moment, and tries again itself.
  defp judged(%{"state" => "refused", "reason" => "policy_unavailable"}, _report, _baseline),
    do: nil

  defp judged(%{"state" => "refused", "reason" => reason}, _report, _baseline),
    do: {:refused, if(reason in @reasons, do: reason, else: "unknown")}

  defp judged(_document, _report, _baseline), do: nil

  # Why exOS refused `baseline`, as its event has it.
  defp reason(baseline) do
    event =
      Repo.one!(
        from e in ExOSBaseline.Event,
          where: e.exos_baseline_id == ^baseline.id and e.name == "refuse"
      )

    event.metadata.comment
  end

  defp refusal?(said), do: match?({:refused, _}, said)

  # The file is on the appliance. Then what exOS says about it.
  defp record!(%{current_state: "sent"} = baseline, said, system),
    do: baseline |> move!("store", nil, system) |> record!(said, system)

  defp record!(%{current_state: "stored"} = baseline, :active, system),
    do: move!(baseline, "activate", nil, system)

  defp record!(%{current_state: "stored"} = baseline, {:refused, reason}, system),
    do: move!(baseline, "refuse", reason, system)

  defp record!(baseline, _said, _system), do: baseline

  defp move!(baseline, event, comment, system) do
    {:ok, baseline} = Governed.transition(baseline, system, event, %{}, comment: comment)
    baseline
  end

  # A report whose highest revision is below the refused one contradicts itself,
  # and each further revision would only be refused again.
  defp refused_for_good?({:refused, reason}, %{current_state: "refused"} = baseline, report),
    do: reason not in @overtaken or highest(report) < baseline.revision

  defp refused_for_good?(_said, _baseline, _report), do: false

  defp next!(values, last, highest, system) do
    same =
      if last && last.revision >= highest do
        document = build!(values, last.revision)
        if document.digest == last.digest, do: document
      end

    if same,
      do: %{baseline: last, bytes: same.bytes},
      else: add!(values, last, revision(highest), system)
  end

  @doc "The baseline that counts, or nil before the first one and after a refusal."
  @spec last() :: ExOSBaseline.t() | nil
  def last, do: Repo.one(from b in ExOSBaseline, where: b.current_state in @counts)

  defp images do
    Repo.all(
      from v in AgentImageVersion, where: v.current_state in @listed, select: v.fingerprint
    )
  end

  defp add!(values, last, revision, system) do
    document = build!(values, revision)
    if last, do: {:ok, _} = Governed.transition(last, system, "supersede")
    baseline = Repo.insert!(%ExOSBaseline{revision: revision, digest: document.digest})
    {:ok, _} = Governed.created(ExOSBaseline.Event, baseline, system, "send")
    %{baseline: baseline, bytes: document.bytes}
  end

  defp build!(values, revision) do
    case Baseline.build(values, revision) do
      {:ok, document} -> document
      {:error, code} -> Repo.rollback(code)
    end
  end

  defp revision(highest) do
    made = Repo.aggregate(ExOSBaseline, :max, :revision) || 0
    max(max(highest, made) + 1, System.os_time(:second))
  end
end
