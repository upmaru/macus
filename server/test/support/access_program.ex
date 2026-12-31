defmodule Macus.TestSupport.AccessProgram do
  @moduledoc """
  A stand-in for the VM and exOS's `exos-incus-access` behind the daemon's
  private route. It checks a list as exOS does (signature, issuer, host, start
  and numbers) and keeps one certificate, whose fingerprint is made of its name.
  It is written after exOS's code and is no evidence for it.

  `runtime` is the state that the daemon reports. Unless it is `"ready"`, there is
  no report and no list arrives.

  `mode` is `:ready`, or what the daemon answers instead: a status, a report, or
  `:failing`, which is a status 503 with the present report as its body.
  `skip` has projects that are not fit for exOS, each with the reason. `corrected`
  and `not_after` are what the report says about them.

  `stalled` has the projects that Incus still covers while it does not answer the
  VM. As in exOS, the report then has the number of the new list, these projects
  and the reason `incus_unavailable`, or the one in `stale`.

  `answer` is what becomes of the next answers to a list: `:given`, `:lost`
  after the list was taken, `:dropped` before that, `:ignored` if the VM says
  yes without taking it, or a status.
  """

  alias Teals.MLDSA65

  @start "9f2c61d04b7e8a35c1d2e3f405162738"

  def start_link(key),
    do:
      Agent.start_link(fn ->
        %{
          key: key.public_key,
          runtime: "ready",
          host: "host-1",
          mode: :ready,
          answer: :given,
          start: @start,
          list: nil,
          stalled: nil,
          stale: "incus_unavailable",
          seen: nil,
          certificate: nil,
          made: 0,
          skip: %{},
          corrected: nil,
          not_after: 2_113_862_400_000,
          # The generations that a damaged disk names, or nil for a whole one.
          damaged: nil,
          base: nil,
          reads: 0,
          sent: []
        }
      end)

  def change(vm, changes), do: Agent.update(vm, &Map.merge(&1, Map.new(changes)))
  def get(vm, field), do: Agent.get(vm, &Map.fetch!(&1, field))

  @doc "Whether the daemon accepts reports and lists, including a PUT after an earlier GET."
  def available(vm, false), do: change(vm, mode: 503, answer: 503)
  def available(vm, true), do: change(vm, mode: :ready, answer: :given)

  @doc "The payloads of the lists that arrived, also of refused ones."
  def sent(vm), do: Agent.get(vm, &Enum.reverse(&1.sent))

  @doc "Another start of the VM. It has the numbers from its disk and no list."
  def restart(vm) do
    Agent.update(vm, fn state ->
      start = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
      seen = if state.damaged, do: nil, else: state.seen
      %{state | start: start, list: nil, seen: seen, base: nil}
    end)
  end

  @doc "A certificate with a name of its own, as if it was made earlier."
  def certificate(name, generation), do: %{name: name, generation: generation}

  def fingerprint(name), do: :crypto.hash(:sha256, name) |> Base.encode16(case: :lower)

  @doc "The projects that the certificate covers now."
  def covered(vm) do
    Agent.get(vm, fn state ->
      cond do
        state.stalled -> state.stalled
        state.list && !state.damaged -> fit(state)
        true -> []
      end
    end)
  end

  defp fit(state), do: state.list["projects"] -- Map.keys(state.skip)

  @doc "The certificate's name, for a report that names one."
  def named(vm), do: Agent.get(vm, &(&1.certificate && !&1.damaged && &1.certificate.name))

  @doc "Answers a request on the daemon's socket."
  def answer(vm, %{method: "GET", target: "/runtime/status"}),
    do:
      if(state = get(vm, :runtime), do: %{status: 200, body: %{state: state}}, else: failure(503))

  def answer(vm, request),
    do: if(get(vm, :runtime) == "ready", do: access(vm, request), else: failure(503))

  defp access(vm, %{method: "GET", target: "/exos/incus-access"}) do
    Agent.get_and_update(vm, fn state ->
      answer =
        case state.mode do
          :ready -> %{status: 200, body: report(state)}
          :failing -> %{status: 503, body: report(state)}
          status when is_integer(status) -> failure(status)
          report -> %{status: 200, body: report}
        end

      {answer, %{state | reads: state.reads + 1}}
    end)
  end

  defp access(vm, %{method: "PUT", target: "/exos/incus-access", body: text}) do
    Agent.get_and_update(vm, fn state ->
      ["v1", payload, signature] = String.split(text, ".")

      [payload, signature] =
        Enum.map([payload, signature], &Base.url_decode64!(&1, padding: false))

      signed = MLDSA65.verify(state.key, "exos-incus-access/1" <> <<0>> <> payload, signature)
      list = Jason.decode!(payload)
      state = %{state | sent: [list | state.sent]}

      cond do
        state.answer == :dropped -> {%{raw: ""}, state}
        state.answer == :ignored -> {%{status: 200, body: report(state)}, state}
        is_integer(state.answer) -> {failure(state.answer), state}
        signed != :ok or not accepted?(list, state) -> {failure(400), state}
        true -> taken(take(state, list))
      end
    end)
  end

  defp taken(%{answer: :lost} = state), do: {%{raw: ""}, state}
  defp taken(state), do: {%{status: 200, body: report(state)}, state}

  defp failure(status), do: %{status: status, body: %{error: %{code: "x", message: "SECRET"}}}

  defp accepted?(list, state) do
    list["issuer"] == "macus" and list["target"] == state.host and list["start"] == state.start and
      newer?(list, state.seen)
  end

  defp newer?(_list, nil), do: true

  defp newer?(list, seen) do
    list["generation"] >= seen["generation"] and
      (list["revision"] > seen["revision"] or
         (list["revision"] == seen["revision"] and content(list) == content(seen)))
  end

  defp content(list), do: Map.take(list, ~w(generation projects revoked))

  defp take(state, list) do
    base = state.base || list["generation"]
    state = %{state | list: list, seen: list, base: base}
    present = state.certificate && state.certificate.generation

    cond do
      state.damaged && list["generation"] <= Enum.max(state.damaged, fn -> base end) -> state
      state.damaged == nil && present && present >= list["generation"] -> state
      true -> make(state, list["generation"])
    end
  end

  defp make(state, generation) do
    made = state.made + 1
    %{state | made: made, damaged: nil, certificate: certificate("made-#{made}", generation)}
  end

  defp report(state) do
    word =
      cond do
        state.list == nil -> "waiting"
        state.damaged || state.stalled -> "refused"
        true -> "ready"
      end

    %{
      state: word,
      reason: reason(word, state),
      start: state.start,
      revision: state.seen["revision"],
      generation: state.seen["generation"],
      projects: projects(word, state),
      skipped: if(word == "ready", do: left_out(state), else: []),
      corrected: state.corrected,
      certificate: if(state.certificate && !state.damaged, do: shown(state))
    }
    |> Map.reject(fn {_, value} -> value == nil end)
  end

  defp left_out(state) do
    for {project, reason} <- state.skip,
        project in state.list["projects"],
        do: %{project: project, reason: reason}
  end

  defp reason("refused", %{damaged: nil, stale: reason}), do: reason
  defp reason("refused", _state), do: "state_damaged"
  defp reason(_word, _state), do: nil

  defp projects("ready", state), do: fit(state)
  defp projects("refused", %{damaged: nil, stalled: names}), do: names
  defp projects(_word, _state), do: []

  defp shown(%{certificate: %{name: name, generation: generation}, not_after: not_after}),
    do: %{fingerprint: fingerprint(name), generation: generation, not_after: not_after}
end
