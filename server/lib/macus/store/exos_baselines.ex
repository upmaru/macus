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
  after it. The caller decides whether to try that.

  ## Not here

  Nothing is sent. **A closed project is left out at once.** exOS then refuses
  every document of the owner that still names it, so whoever sends baselines has
  to wait until exOS confirmed owner grants without the project.

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.ExOS.Baseline
  alias Macus.Repo
  alias Macus.Store.{Actor, AgentImageVersion, AgentProjects, ExOSBaseline, Governed}

  @counts ["sent", "stored", "active"]
  @listed ["current", "previous"]
  @highest 9_007_199_254_740_991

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
    Repo.transaction(fn ->
      system = Actor.system() || Repo.rollback(:no_system_actor)
      values = %{host: host, vm: vm, projects: AgentProjects.list(), images: images()}
      last = last()

      same =
        if last && last.revision >= highest do
          document = build!(values, last.revision)
          if document.digest == last.digest, do: document
        end

      if same,
        do: %{baseline: last, bytes: same.bytes},
        else: add!(values, last, revision(highest), system)
    end)
  end

  def next(_host, _vm, _highest), do: {:error, :no_report}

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
