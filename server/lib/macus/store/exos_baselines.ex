defmodule Macus.Store.ExOSBaselines do
  @moduledoc """
  The baselines that Macus made for exOS (`Macus.Store.ExOSBaseline`).

  The store is their only source: the agent projects
  (`Macus.Access.Projects.list/1`), and the versions of images
  (`Macus.Access.ImageVersion`) that are `current` or `previous`. `next/3`
  makes the document (`Macus.ExOS.Baseline`) and compares it with the last one.
  What the owner no longer wants can stay in it for a while, as follows.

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

  ## More and less

  exOS refuses every owner grants document of which one entry goes beyond the
  baseline. So something new gets into the baseline first, and something that the
  owner no longer wants leaves it last (design decision 5 of
  `deliver-exos-baseline`).

  A closed project, a version of an image that is not wanted any more and a limit
  of a larger VM stay in the baseline while the owner's document in exOS names
  them (`Macus.Store.OwnerGrants`), whoever wrote the entry. They also stay while
  a document of Macus can still arrive, and while Macus has not looked yet. Before
  agents have ever used exOS there is none, and nothing has to stay.

  Only what the last baseline had can stay. A name in the owner's document puts
  nothing into a baseline.

  `Macus.ExOS.OwnerGrantsDelivery` writes the owner grants. `bounds/1` tells
  it what may be in them now.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Access.{ImageVersion, Projects}
  alias Macus.ExOS.{Baseline, OwnerGrants}
  alias Macus.{Repo, Store}

  alias Macus.Store.{
    Actor,
    Event,
    ExOSBaseline,
    Governed,
    OwnerGrant,
    WorkloadRoutes
  }

  @counts ["sent", "stored", "active"]
  @listed ["current", "previous"]
  @kinds %{"projects" => "project", "images" => "image", "limits" => "limit"}
  @most 256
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

  @typedoc """
  What may be in the owner grants now. `baseline` is the one of exOS without what
  the owner no longer wants, and without any grant or approver while another one is
  on its way. `wanted` is nil if Macus has made no baseline. Otherwise it has the
  `images` that an entry may keep, by name the `versions` that it can get, by version
  the `names` under which the owner ever allowed it, and the `limits` of the VM. With
  `last` exOS uses the last baseline that Macus made, so an entry can get more.

  `coming` says what a baseline on its way can still bring, so its absence is no
  refusal: `:all` if exOS has not said anything about the last one, and otherwise the
  open projects that the last one does not have yet. For a baseline in force that has
  all of them, and for a refused one, it is empty.
  """
  @type bounds :: %{
          baseline: map(),
          coming: :all | [String.t()],
          wanted:
            nil
            | %{
                images: [String.t()],
                versions: %{String.t() => [String.t()]},
                names: %{String.t() => [String.t()]},
                limits: Baseline.limits(),
                last: boolean()
              }
        }

  @typedoc """
  A `project`, an `image` or a `limit` that is still in the baseline, and the first
  entries that Macus did not write.
  """
  @type waiting :: %{kind: String.t(), value: String.t(), entries: [String.t()]}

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
    Repo.transaction(fn -> next!(values(host, vm, used()), last(), highest, system!()) end)
  end

  def next(_host, _vm, _highest), do: {:error, :no_report}

  @doc """
  Records what `found` says about the last baseline, and gives the next step:

    * `:active`: exOS uses the baseline that it should have.
    * `:activated`: the same, and it is recorded only now.
    * `:stored`: the appliance has it, and exOS has not said that it uses it.
    * `{:send, bytes}`: the appliance has to get these bytes. They are recorded.
    * `{:refused, reason}`: exOS does not take it, and nothing else is tried.

  Calling it again with the same answer records nothing more. An error changes
  nothing.
  """
  @spec reconcile(Baseline.host(), Baseline.vm(), found()) ::
          {:ok, :active | :activated | :stored | {:send, binary()} | {:refused, String.t()}}
          | {:error, :no_system_actor | String.t()}
  def reconcile(host, vm, %{sha256: sha256, report: report}) do
    Repo.transaction(fn ->
      system = system!()
      latest = latest()
      earlier = latest && latest.current_state
      there? = latest != nil and "sha256:#{sha256}" == latest.digest
      report = report(report, host.host)
      said = if there?, do: said(report, latest)
      latest = if there?, do: record!(latest, said, system), else: latest
      latest = resize!(latest, size!(vm), system)
      used = used()
      drop!(used, system)
      values = values(host, vm, used)
      same? = latest != nil and build!(values, latest.revision).digest == latest.digest

      cond do
        same? and said == :active and latest.current_state == "active" ->
          if earlier == "active", do: :active, else: :activated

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

  @doc """
  What `found` says about the last baseline for the host ID `host`, as `reconcile/3` judges
  it. It records nothing. `:waiting` is everything that is neither in force nor refused for
  good, also a new baseline that is still to be sent.
  """
  @spec judge(String.t(), found()) :: :active | :waiting | {:refused, String.t()}
  def judge(host, %{sha256: sha256, report: report}) do
    latest = latest()
    report = report(report, host)

    if latest != nil and "sha256:#{sha256}" == latest.digest do
      case said(report, latest) do
        :active when latest.current_state in @counts ->
          :active

        nil when latest.current_state == "refused" ->
          {:refused, reason(latest)}

        {:refused, reason} when latest.current_state in ["sent", "stored", "refused"] ->
          if reason in @overtaken and highest(report) >= latest.revision,
            do: :waiting,
            else: {:refused, reason}

        _ ->
          :waiting
      end
    else
      :waiting
    end
  end

  defp system!, do: Actor.system() || Repo.rollback(:no_system_actor)

  # What the baseline should have: all that the owner wants, and what exOS still
  # needs of the last one.
  defp values(host, vm, used) do
    size = size!(vm)
    had = had()
    open = Projects.list(:policy)
    closed = for name <- had.projects -- open, used?(used, "projects", name), do: name
    # Too many closed ones let new ones wait. The seed must not.
    {before, new} = Enum.split_with(open, &(&1 in had.projects))
    projects = if length(open) <= @most, do: Enum.take(closed ++ before ++ new, @most), else: open

    limits = for {name, most} <- had.limits, do: {name, still(used, name, most, size[name])}

    %{
      host: host,
      vm: vm,
      size: size,
      projects: projects,
      images: images(),
      limits: Map.new(limits)
    }
  end

  defp size!(vm) do
    case Baseline.limits(vm) do
      {:ok, size} -> size
      {:error, code} -> Repo.rollback(code)
    end
  end

  # What the last baseline had. exOS never used a refused one, so the one before it
  # counts too.
  defp had do
    recent = Repo.all(from b in ExOSBaseline, order_by: [desc: b.revision])
    {refused, others} = Enum.split_while(recent, &(&1.current_state == "refused"))
    all = refused ++ Enum.take(others, 1)

    %{
      projects: all |> Enum.flat_map(& &1.projects) |> Enum.uniq(),
      limits: Enum.reduce(all, %{}, &Map.merge(&1.limits, &2, fn _name, a, b -> max(a, b) end))
    }
  end

  # What may still be named at exOS: `:all` if that is not known, otherwise what
  # the owner's document there names.
  defp used do
    case Store.OwnerGrants.active() do
      nil -> if agents_use_exos?(), do: :all, else: %{}
      document -> if Store.OwnerGrants.open?(), do: :all, else: document.names
    end
  end

  defp agents_use_exos?,
    do: WorkloadRoutes.current() != "direct" or Store.OwnerGrants.sent?()

  defp used?(:all, _kind, _value), do: true
  defp used?(used, kind, value), do: Map.has_key?(used[kind] || %{}, value)

  # The limit that has to stay: the highest that is named, if the VM gives less now.
  defp still(:all, _name, most, now), do: max(most, now)

  defp still(used, name, most, now),
    do: max(min(most, get_in(used, ["limits", name, "most"]) || 0), now)

  # The limits of the present VM. A smaller number of CPUs alone changes no part of
  # the baseline while exOS still needs the earlier one.
  defp resize!(nil, _size, _system), do: nil
  defp resize!(%{size: size} = latest, size, _system), do: latest

  defp resize!(latest, size, system) do
    {:ok, latest} = Governed.transition(latest, system, "resize", %{size: size})
    latest
  end

  defp latest, do: Repo.one(from b in ExOSBaseline, order_by: [desc: b.revision], limit: 1)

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
    event = Repo.one!(from e in Event.of(baseline), where: e.name == "refuse")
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

  @doc "Whether the baseline that counts has the project `name`."
  @spec has?(String.t()) :: boolean()
  def has?(name), do: match?(%{}, last()) and name in last().projects

  @doc "Whether exOS uses the baseline that counts, and it has the project `name`."
  @spec in_force?(String.t()) :: boolean()
  def in_force?(name), do: match?(%{current_state: "active"}, last()) and has?(name)

  @doc "The versions of images that a baseline made now has, newest first."
  @spec images() :: [String.t()]
  def images, do: Enum.map(listed(), & &1.fingerprint)

  defp listed do
    Repo.all(
      from v in ImageVersion,
        where: v.current_state in @listed,
        order_by: [desc: v.id],
        preload: :agent_image
    )
  end

  # The versions that agents may use: of each image that the owner allows the
  # present one and the one before it. The second list has the others.
  defp sorted_versions do
    listed = listed()

    wanted =
      for {_id, versions} <- Enum.group_by(listed, & &1.agent_image_id),
          {previous, current} = Enum.split_with(versions, &(&1.current_state == "previous")),
          version <- current ++ Enum.take(previous, 1),
          version.agent_image.current_state == "active",
          do: version

    {wanted, listed -- wanted}
  end

  # A version that nobody wants and exOS does not need any more leaves the list. The
  # same one under another name stays.
  defp drop!(used, system) do
    {wanted, others} = sorted_versions()
    prints = Enum.map(wanted, & &1.fingerprint)

    for version <- others,
        version.fingerprint in prints or not used?(used, "images", version.fingerprint) do
      version =
        if version.current_state == "current",
          do: move!(version, "replace", nil, system),
          else: version

      move!(version, "drop", nil, system)
    end
  end

  @doc "What may be in the owner grants now, while exOS uses `baseline`."
  @spec bounds(map()) :: bounds()
  def bounds(baseline) do
    case latest() do
      nil ->
        %{baseline: baseline, coming: [], wanted: nil}

      latest ->
        last? = OwnerGrants.digest(baseline) == latest.digest
        {images, versions} = usable(baseline)

        wanted = %{
          images: images,
          versions: versions,
          names: names(),
          limits: latest.size,
          last: last?
        }

        if last? or latest.current_state == "refused" do
          within = fn all -> Enum.map(all, &within(&1, wanted)) end

          %{
            baseline: Map.update!(baseline, "grants", within),
            coming: Projects.list(:policy) -- latest.projects,
            wanted: wanted
          }
        else
          # Another baseline is on its way. It may have less than this one.
          baseline = Map.merge(baseline, %{"grants" => [], "approvers" => []})
          %{baseline: baseline, coming: :all, wanted: wanted}
        end
    end
  end

  # The versions that an entry may keep, and by name those that it can get, because
  # `baseline` has them. An older version stays until the newer ones are there, but
  # not of an image that the owner removed.
  defp usable(baseline) do
    there = Enum.flat_map(baseline["grants"], &(&1["images"] || []))
    {versions, others} = sorted_versions()
    {ready, missing} = Enum.split_with(versions, &(&1.fingerprint in there))
    late = Enum.map(missing, & &1.agent_image_id)
    kept = versions ++ Enum.filter(others, &(&1.agent_image_id in late))

    {kept |> Enum.map(& &1.fingerprint) |> Enum.uniq(),
     Enum.group_by(ready, & &1.agent_image.name, & &1.fingerprint)}
  end

  # Every version that the store knows, also one that is not listed any more.
  defp names do
    from(v in ImageVersion,
      join: i in assoc(v, :agent_image),
      distinct: true,
      select: {v.fingerprint, i.name}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp within(grant, wanted) do
    grant =
      if grant["images"],
        do: Map.update!(grant, "images", &Enum.filter(&1, fn i -> i in wanted.images end)),
        else: grant

    if grant["limits"], do: Map.update!(grant, "limits", &lower(&1, wanted.limits)), else: grant
  end

  @doc "Each of `limits`, or the one of `most` with the same name if that is lower."
  @spec lower(Baseline.limits(), Baseline.limits()) :: Baseline.limits()
  def lower(limits, most),
    do: Map.new(limits, fn {name, limit} -> {name, min(limit, most[name] || limit)} end)

  # What the last baseline has and the owner no longer wants.
  defp unwanted, do: unwanted(latest())

  defp unwanted(nil), do: []

  defp unwanted(%{size: size}) do
    had = had()
    {wanted, others} = sorted_versions()
    prints = others |> Enum.map(& &1.fingerprint) |> Enum.uniq()

    for(name <- had.projects -- Projects.list(:policy), do: {"projects", name}) ++
      for(print <- prints -- Enum.map(wanted, & &1.fingerprint), do: {"images", print}) ++
      for {name, most} <- had.limits, now = size[name], most > now, do: {"limits", name}
  end

  @doc """
  Whether the owner's document in exOS has to be read, because the baseline has
  something that the owner no longer wants.
  """
  @spec leaving?() :: boolean()
  def leaving?, do: used() != %{} and unwanted() != []

  @doc "Whether the baseline can get shorter now."
  @spec shorter?() :: boolean()
  def shorter? do
    case used() do
      :all -> false
      used -> Enum.any?(unwanted(), &(not needed?(used, &1)))
    end
  end

  defp needed?(used, {"limits", name}) do
    most = had().limits[name]
    still(used, name, most, latest().size[name]) == most
  end

  defp needed?(used, {kind, value}), do: used?(used, kind, value)

  @doc """
  What stays in the baseline although the owner no longer wants it, because entries
  name it that Macus did not write and does not change. The owner has to correct
  them. They have the names that exOS gives them, such as `grants/ID` or
  `approvers/0`. What only waits for Macus itself is not in the list.
  """
  @spec waiting() :: [waiting()]
  def waiting do
    names = with %{names: names} <- Store.OwnerGrants.active(), do: names

    for {kind, value} <- unwanted(),
        entries = names && others(names[kind][value], kind, value),
        entries not in [nil, []],
        do: %{kind: @kinds[kind], value: value, entries: entries}
  end

  @doc """
  Whether exOS refused the last document of Macus for an entry beyond the baseline, and has
  had no other document since. Without one in `outside/0`, nobody can say which entry it is.
  """
  @spec outside_refused?() :: boolean()
  def outside_refused? do
    last = from g in OwnerGrant, where: g.from_macus, order_by: [desc: g.id], limit: 1

    with %{} = document <- Store.OwnerGrants.active(),
         %{current_state: "refused"} = refused <- Repo.one(last),
         :gt <- DateTime.compare(refused.updated_at, document.updated_at) do
      event = from e in Event.of(refused), where: e.name == "refuse", order_by: [desc: e.id]
      match?(%{metadata: %{comment: "policy_outside_baseline"}}, Repo.one(limit(event, 1)))
    else
      _ -> false
    end
  end

  defp others(%{"others" => most, "entries" => entries}, "limits", name),
    do: if(most > latest().size[name], do: entries, else: [])

  defp others(entries, _kind, _value), do: entries

  @doc """
  What entries of the owner have that the baseline does not, as after a restored data
  disk or with a lost store. exOS then takes no document of Macus until the owner has
  corrected them. The baseline does not get longer for them. They are in the form of
  `waiting/0`, which has those that the baseline still covers.

  This is the document that exOS had when Macus looked last. Only projects, images and
  limits are compared, because nothing else in a baseline of Macus changes.
  """
  @spec outside() :: [waiting()]
  def outside do
    with %{names: names} <- Store.OwnerGrants.active(),
         %{} <- latest() do
      had = had()
      images = images()

      for {kind, inside?} <- [
            {"projects", fn name, _entries -> name in had.projects end},
            {"images", fn print, _entries -> print in images end},
            {"limits", fn name, %{"others" => most} -> most <= (had.limits[name] || 0) end}
          ],
          {value, named} <- Enum.sort(names[kind] || %{}),
          not inside?.(value, named),
          entries = if(kind == "limits", do: named["entries"], else: named),
          entries != [],
          do: %{kind: @kinds[kind], value: value, entries: entries}
    else
      nil -> []
    end
  end

  defp add!(values, last, revision, system) do
    document = build!(values, revision)
    if last, do: {:ok, _} = Governed.transition(last, system, "supersede")

    baseline =
      Repo.insert!(%ExOSBaseline{
        revision: revision,
        digest: document.digest,
        projects: Enum.sort(values.projects),
        limits: Map.merge(values.size, values.limits),
        size: values.size
      })

    {:ok, _} = Governed.created(baseline, system, "send")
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
