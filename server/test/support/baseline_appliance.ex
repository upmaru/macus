defmodule Macus.TestSupport.BaselineAppliance do
  @moduledoc """
  An appliance that takes the baseline of exOS's policy, behind the daemon's
  socket. The bridge and exOS are fixtures. What this exOS says are the report
  fixtures of upmaru/exos, with the host, hash, revision and digest of the test
  in them.

  Its rules are those of exOS for a revision (`newer/2` in its
  `lib/exos/policy/store.ex`): below the highest used one it is older, equal to it
  the same document or a conflict, and above it a new one. `look/1` stands for
  exOS reading the file, which it does by itself within five seconds.
  """

  alias Macus.Configuration
  alias Macus.TestSupport.HTTPFixture

  @fixtures Path.expand("../fixtures", __DIR__)
  @config %{"cpu_count" => 4, "memory_mib" => 4096, "data_disk_gib" => 32}
  @none %{"state" => "absent", "sha256" => nil, "reader_key_id" => nil, "host_id" => nil}

  # `disk` is what exOS keeps on the data disk: the active revision, and the
  # digest of each used one. `exos` is the host of the seed that exOS runs with.
  @new %{
    config: @config,
    supported: true,
    file: nil,
    report: nil,
    exos: nil,
    seed: @none,
    disk: %{active: nil, used: %{}},
    get: :ok,
    after_get: nil,
    put: :ok,
    seen: []
  }

  @doc """
  Starts it on the daemon's socket of `state`. Returns what the functions here take.
  `other` answers the requests for the targets of `Macus.TestSupport.AccessProgram`, which
  is behind the same socket.
  """
  def start!(%Configuration{} = state, other \\ nil) do
    {:ok, agent} = Agent.start_link(fn -> @new end)
    path = Configuration.runtime_socket(state)

    ExUnit.Callbacks.start_supervised!(
      {HTTPFixture,
       transport: :gen_tcp,
       path: path,
       handler: fn request ->
         if other && request.target in ["/exos/incus-access", "/runtime/status"],
           do: other.(request),
           else: answer(agent, request)
       end}
    )

    agent
  end

  def set!(agent, changes), do: Agent.update(agent, &Map.merge(&1, Map.new(changes)))
  def get(agent, key), do: Agent.get(agent, &Map.fetch!(&1, key))

  @doc "The requests that change something, in order: `{:baseline | :seed, bytes}`."
  def sent(agent), do: agent |> get(:seen) |> Enum.reverse()

  @doc "The baselines that were sent, in order."
  def baselines(agent), do: for({:baseline, bytes} <- sent(agent), do: bytes)

  @doc "A new root: no file, no seed, and exOS does not run. The data disk stays."
  def new_root!(agent) do
    Agent.update(agent, fn state ->
      host = state.exos || state.seed["host_id"]
      %{state | file: nil, report: nil, exos: nil, seed: %{@none | "host_id" => host}}
    end)
  end

  @doc "exOS runs with a seed for `host` and has not looked at the file yet."
  def run!(agent, host), do: set!(agent, exos: host, report: nil)

  @doc "exOS reads the file."
  def look(agent), do: Agent.update(agent, &looked/1)

  @doc "The report fixture `name` with the values at `changes`, a map of paths."
  def fixture(name, changes) do
    fixture =
      @fixtures
      |> Path.join("exos-policy-report-v1-#{name}.json")
      |> File.read!()
      |> Jason.decode!()

    Enum.reduce(changes, fixture, fn {path, value}, report ->
      put_in(report, path, value)
    end)
  end

  def sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp looked(%{exos: nil} = state), do: state

  defp looked(%{file: nil, disk: disk} = state) do
    report =
      fixture("missing", %{
        ["mode"] => "baseline",
        ["target"] => state.exos,
        ["active"] => active(disk),
        ["highest_revision"] => highest(disk)
      })

    %{state | report: report}
  end

  defp looked(%{file: file, disk: disk} = state) do
    %{"revision" => revision, "target" => target} = Jason.decode!(file)
    digest = "sha256:" <> sha256(file)
    highest = highest(disk) || 0

    {name, reason, disk} =
      cond do
        target != state.exos -> {"refused", "policy_wrong_target", disk}
        revision < highest -> {"refused", "policy_older", disk}
        disk.used[revision] in [nil, digest] -> {"active", nil, use!(disk, revision, digest)}
        true -> {"refused", "policy_revision_conflict", disk}
      end

    report =
      fixture(name, %{
        ["target"] => state.exos,
        ["document", "reason"] => reason,
        ["document", "sha256"] => sha256(file),
        ["active"] => active(disk),
        ["highest_revision"] => highest(disk)
      })

    %{state | report: report, disk: disk}
  end

  defp use!(disk, revision, digest),
    do: %{active: revision, used: Map.put(disk.used, revision, digest)}

  defp active(%{active: nil}), do: nil
  defp active(disk), do: %{"revision" => disk.active, "digest" => disk.used[disk.active]}
  defp highest(disk), do: disk.used |> Map.keys() |> Enum.max(fn -> nil end)

  defp answer(agent, %{method: "GET", target: "/runtime/health"}),
    do: %{status: 200, body: %{exos_seed: get(agent, :seed)}}

  defp answer(agent, %{method: "GET", target: "/runtime/config"}),
    do: %{status: 200, body: get(agent, :config)}

  defp answer(agent, %{method: "GET", target: "/exos/policy"}) do
    answer =
      case get(agent, :get) do
        :ok -> %{status: 200, body: Agent.get(agent, &state/1)}
        %{} = scripted -> scripted
      end

    # What happens once before the answer arrives.
    if meanwhile = Agent.get_and_update(agent, &{&1.after_get, %{&1 | after_get: nil}}),
      do: meanwhile.()

    answer
  end

  # `put`: `:ok`, `:lost` once it is stored, or an answer without storing it.
  defp answer(agent, %{method: "PUT", target: "/exos/policy", body: body}) do
    Agent.get_and_update(agent, fn state ->
      state = %{state | seen: [{:baseline, body} | state.seen]}
      stored = if state.supported, do: %{state | file: body}, else: state

      case state.put do
        :ok -> {%{status: 200, body: state(stored)}, stored}
        :lost -> {%{raw: ""}, stored}
        %{} = scripted -> {scripted, state}
      end
    end)
  end

  # exOS starts with the seed and reads the file then.
  defp answer(agent, %{method: "PUT", target: "/exos/seed", body: body}) do
    document = Jason.decode!(body)
    reader = Base.url_decode64!(document["reader"]["public_key"], padding: false)
    host = document["host_id"]
    seed = %{"state" => "installed", "sha256" => sha256(body), "reader_key_id" => sha256(reader)}

    Agent.update(agent, fn state ->
      looked(%{
        state
        | seen: [{:seed, body} | state.seen],
          seed: Map.put(seed, "host_id", host),
          exos: host
      })
    end)

    %{status: 200, body: seed}
  end

  defp state(%{supported: false}), do: %{state: "unsupported", sha256: nil, report: nil}
  defp state(%{file: nil} = state), do: %{state: "missing", sha256: nil, report: state.report}

  defp state(%{file: file} = state),
    do: %{state: "installed", sha256: sha256(file), report: state.report}
end
