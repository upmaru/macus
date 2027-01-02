defmodule Macus.ExOS.SeedDelivery do
  @moduledoc """
  Keeps the exOS seed on the appliance equal to the one of this Mac.

  Runtime health names the installed seed by its SHA-256 and its reader key.
  This process reads that at intervals and sends the seed whenever either
  differs, for example after an upgrade has replaced the appliance's root or
  when the key was replaced, and while exOS has not restarted with it. The
  appliance restarts exOS only for a seed exOS does not have.

  It decides from health alone, so there is nothing to store: a server that
  starts again asks again. After a failure it also reads health first, because
  a delivery without an answer may have arrived.

  ## Configuration

  `config :macus, Macus.ExOS.SeedDelivery, seed: {module, function, args}`
  names a function that returns `{:ok, values}` for `Macus.ExOS.Seed.build/1`.
  Without it this process does not start. `compare` and `settle` name functions
  in the same way. They are called before it, in this order, with the installed
  seed's report as the last argument. No seed is sent unless both return `:ok`.
  `compare` looks only at the host of the data disk, and `host/1` has its
  result, whatever `settle` finds wrong with a key. `baseline` is called between
  them, with the client as the last argument. It sends the baseline of exOS's
  policy (`Macus.ExOS.BaselineDelivery`), because exOS starts with the seed and
  reads the baseline then. The seed waits as long as another try can still bring
  the baseline there first. A release sets all of them
  (`Macus.ExOS.Identity`), and `signer` for `Macus.Incus.Access.Delivery`.
  `interval_ms` changes how often health is read.

  Neither the seed nor the baseline nor a part of them is logged or kept in this
  process.
  """

  use GenServer

  require Logger

  alias Macus.Configuration
  alias Macus.ExOS.{BaselineDelivery, Identity, Seed}
  alias Macus.Runtime
  alias Macus.Runtime.{Client, Response}

  @interval 30_000
  @longest 300_000
  # Longer than the daemon waits for the appliance to restart exOS (135 s).
  @delivery_timeout 150_000
  # exOS reads a new baseline within five seconds.
  @soon 6_000

  @typedoc """
  What the last check found. Only the outcomes after `:no_baseline` are
  failures. `:no_baseline` means that the seed waits for the baseline.
  """
  @type outcome ::
          :current
          | :delivered
          | :not_ready
          | :unsupported
          | :no_baseline
          | :no_seed
          | {:problem, Identity.problem()}
          | :refused
          | :failed

  @doc "The delivery process of a serving gateway, if a seed is configured."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(%Macus.Gateway{state: state, uid: uid}) do
    env = Application.get_env(:macus, __MODULE__, [])

    case env[:seed] do
      nil ->
        []

      {_module, _function, _args} = seed ->
        {:ok, client} = Client.new(state, uid)
        opts = [client: client, seed: seed, name: name(state)]
        opts = opts ++ Keyword.take(env, [:compare, :baseline, :settle, :interval_ms])
        [{__MODULE__, opts}]
    end
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  defp name(state), do: {:via, Registry, {Macus.Store.registry(), key(state)}}
  defp key(state), do: {__MODULE__, Configuration.gateway_dir(state)}

  @doc "Compares with the appliance now. Does nothing if this process does not run."
  @spec kick(Configuration.t()) :: :ok
  def kick(state), do: GenServer.cast(name(state), :check)

  @doc "What kept the last check from sending a seed, or nil. Does not wait for a check."
  @spec problem(Configuration.t()) :: Identity.problem() | nil
  def problem(state) do
    case Registry.lookup(Macus.Store.registry(), key(state)) do
      [{_pid, {{:problem, reason}, _host}}] -> reason
      _ -> nil
    end
  end

  @doc """
  Whether what is signed for this Mac's host may go to the appliance. `:ok` if
  the last check found that the data disk has this host or none, also if no seed
  can be made or exOS did not take it. `:unknown` without such a check. Does not
  wait for one.
  """
  @spec host(Configuration.t()) :: :ok | :other_host | :unknown
  def host(state), do: elem(verification(state), 0)

  @doc """
  The host check and a reference that lasts only while the disk stays verified.
  A caller can detect a gap even when it spans none of its own checks.
  """
  @spec verification(Configuration.t()) :: {:ok, reference()} | {:other_host | :unknown, nil}
  def verification(state) do
    case Registry.lookup(Macus.Store.registry(), key(state)) do
      [{_pid, {_outcome, verification}}] -> verification
      _ -> {:unknown, nil}
    end
  end

  @impl true
  def init(opts) do
    if dir = delivers_to(opts[:name], opts[:baseline]),
      do: BaselineDelivery.register(dir, Keyword.fetch!(opts, :client))

    state = %{
      client: Keyword.fetch!(opts, :client),
      seed: Keyword.fetch!(opts, :seed),
      compare: opts[:compare],
      baseline: opts[:baseline],
      settle: opts[:settle],
      name: opts[:name],
      timer: nil,
      interval: Keyword.get(opts, :interval_ms, @interval),
      failures: 0,
      outcome: nil,
      # The outcome of `BaselineDelivery`, or nil if it was not asked.
      had: nil
    }

    {:ok, state, {:continue, :check}}
  end

  # The gateway directory for which this process also delivers a baseline.
  defp delivers_to({:via, Registry, {_registry, {__MODULE__, dir}}}, baseline)
       when baseline != nil,
       do: dir

  defp delivers_to(_name, _baseline), do: nil

  @impl true
  def handle_continue(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_info(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_cast(:check, state), do: {:noreply, check(state)}

  defp check(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    {outcome, host, baseline} = compare(state)
    if baseline != state.had, do: BaselineDelivery.log(baseline)

    if dir = delivers_to(state.name, state.baseline),
      do: BaselineDelivery.saw(dir, state.client, baseline)

    if outcome != state.outcome, do: log(outcome)
    publish(state.name, {outcome, host})
    failed? = failure?(outcome) or baseline == :failed
    failures = if failed?, do: state.failures + 1, else: 0

    # What the appliance has now is recorded at once, and what exOS says about a
    # baseline soon. Each is asked for only once. A `kick/1` can find a baseline that
    # exOS has not read yet, and must not make the next check a late one.
    wait =
      cond do
        outcome == :delivered and state.outcome != :delivered -> 0
        baseline in [:delivered, :stored] and state.had != baseline -> min(state.interval, @soon)
        true -> delay(state.interval, failures)
      end

    timer = Process.send_after(self(), :check, wait)
    %{state | outcome: outcome, had: baseline, failures: failures, timer: timer}
  end

  defp failure?({:problem, _}), do: true
  defp failure?(outcome), do: outcome in [:no_seed, :refused, :failed]

  # For `problem/1` and `host/1`, which must not wait for a delivery.
  defp publish({:via, Registry, {registry, key}}, {outcome, host}) do
    Registry.update_value(registry, key, fn
      {_, {:ok, ref}} when host == :ok -> {outcome, {:ok, ref}}
      _ when host == :ok -> {outcome, {:ok, make_ref()}}
      _ -> {outcome, {host, nil}}
    end)
  end

  defp publish(nil, _value), do: :ok

  @doc false
  # A refused seed stays refused, and each failed restart of exOS is one more,
  # so failures wait longer each time.
  def delay(interval, failures),
    do: min(interval * Integer.pow(2, min(failures, 10)), max(interval, @longest))

  # An exception could carry the seed into a crash report.
  defp guarded(fun) do
    fun.()
  catch
    _, _ -> :failed
  end

  # The outcome, what `host/1` says and the outcome of the baseline. The host is
  # compared first and by itself, so nothing that goes wrong with a key, a
  # baseline or a seed changes it. Without it nothing else is asked or sent.
  defp compare(state) do
    case guarded(fn -> compared(state) end) do
      {:ok, installed} ->
        host = if state.compare, do: :ok, else: :unknown
        baseline = guarded(fn -> baseline(state) end)
        {guarded(fn -> bring_in_line(state, installed, baseline) end), host, baseline}

      {:problem, :other_host} = outcome ->
        {outcome, :other_host, nil}

      outcome ->
        {outcome, :unknown, nil}
    end
  end

  defp compared(%{client: client, compare: compare}) do
    with {:ok, installed} <- installed(client),
         :ok <- ask(compare, installed),
         do: {:ok, installed}
  end

  defp baseline(%{baseline: nil}), do: nil

  defp baseline(%{baseline: {module, function, args}, client: client}),
    do: apply(module, function, args ++ [client])

  defp bring_in_line(%{client: client, settle: settle} = state, installed, baseline) do
    {module, function, args} = state.seed

    with :ok <- ask(settle, installed),
         {:seed, {:ok, values}} <- {:seed, apply(module, function, args)},
         {:seed, {:ok, seed}} <- {:seed, Seed.build(values)} do
      cond do
        same?(installed, seed) -> :current
        BaselineDelivery.seed_may_follow?(baseline) -> deliver(client, seed)
        true -> :no_baseline
      end
    else
      {:seed, _} -> :no_seed
      outcome -> outcome
    end
  end

  defp ask(nil, _installed), do: :ok

  defp ask({module, function, args}, installed) do
    case apply(module, function, args ++ [installed]) do
      :ok -> :ok
      # A helper that cannot name the data disk's host. An upgrade replaces it.
      {:error, :host_unreported} -> :unsupported
      {:error, reason} -> {:problem, reason}
    end
  end

  defp installed(client) do
    with {:ok, %Response{status: 200, body: body}} <- Runtime.health(client),
         {:ok, %{} = health} <- Jason.decode(body) do
      case health do
        %{"exos_seed" => %{} = installed} -> {:ok, installed}
        # A helper from before the seed port. An upgrade replaces it.
        _ -> :unsupported
      end
    else
      # Stopped, starting or upgrading.
      _ -> :not_ready
    end
  end

  # A `pending` seed is on the appliance, but exOS has not restarted with it.
  defp same?(installed, seed) do
    installed["state"] in ["installed", "unchanged"] and installed["sha256"] == seed.sha256 and
      installed["reader_key_id"] == seed.reader_key_id
  end

  defp deliver(client, seed) do
    case Runtime.deliver_exos_seed(client, seed.bytes, timeout_ms: @delivery_timeout) do
      {:ok, %Response{status: 200, body: body}} ->
        with {:ok, %{} = installed} <- Jason.decode(body), true <- same?(installed, seed) do
          :delivered
        else
          _ -> :failed
        end

      {:ok, %Response{status: 400}} ->
        :refused

      _ ->
        :failed
    end
  end

  defp log(:delivered), do: Logger.info("exOS seed delivered to the appliance")

  defp log({:problem, reason}),
    do: Logger.warning("exOS seed not delivered: #{elem(Identity.describe(reason), 0)}")

  defp log(:no_baseline),
    do: Logger.warning("exOS seed not delivered: the baseline has to be there before it")

  defp log(:no_seed), do: Logger.warning("exOS seed not delivered: this Mac has no valid seed")
  defp log(:refused), do: Logger.warning("exOS seed not delivered: the appliance refused it")
  defp log(:failed), do: Logger.warning("exOS seed not delivered: no success reported, retrying")
  defp log(_), do: :ok
end
