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
  No release sets it yet, and without it this process does not start.
  `interval_ms` changes how often health is read.

  Neither the seed nor a part of it is logged or kept in this process.
  """

  use GenServer

  require Logger

  alias Macus.ExOS.Seed
  alias Macus.Runtime
  alias Macus.Runtime.{Client, Response}

  @interval 30_000
  @longest 300_000
  # Longer than the daemon waits for the appliance to restart exOS (135 s).
  @delivery_timeout 150_000

  @typedoc """
  What the last check found. Only the outcomes after `:unsupported` are
  failures.
  """
  @type outcome ::
          :current
          | :delivered
          | :not_ready
          | :unsupported
          | :no_seed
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
        opts = [client: client, seed: seed] ++ Keyword.take(env, [:interval_ms])
        [{__MODULE__, opts}]
    end
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl true
  def init(opts) do
    state = %{
      client: Keyword.fetch!(opts, :client),
      seed: Keyword.fetch!(opts, :seed),
      interval: Keyword.get(opts, :interval_ms, @interval),
      failures: 0,
      outcome: nil
    }

    {:ok, state, {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, check(state)}

  @impl true
  def handle_info(:check, state), do: {:noreply, check(state)}

  defp check(state) do
    outcome = guarded(state)
    if outcome != state.outcome, do: log(outcome)
    failures = if outcome in [:no_seed, :refused, :failed], do: state.failures + 1, else: 0
    Process.send_after(self(), :check, delay(state.interval, failures))
    %{state | outcome: outcome, failures: failures}
  end

  @doc false
  # A refused seed stays refused, and each failed restart of exOS is one more,
  # so failures wait longer each time.
  def delay(interval, failures),
    do: min(interval * Integer.pow(2, min(failures, 10)), max(interval, @longest))

  # An exception could carry the seed into a crash report.
  defp guarded(state) do
    compare(state)
  catch
    _, _ -> :failed
  end

  defp compare(%{client: client, seed: {module, function, args}}) do
    with {:ok, installed} <- installed(client),
         {:seed, {:ok, values}} <- {:seed, apply(module, function, args)},
         {:seed, {:ok, seed}} <- {:seed, Seed.build(values)} do
      if same?(installed, seed), do: :current, else: deliver(client, seed)
    else
      {:seed, _} -> :no_seed
      outcome -> outcome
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
  defp log(:no_seed), do: Logger.warning("exOS seed not delivered: this Mac has no valid seed")
  defp log(:refused), do: Logger.warning("exOS seed not delivered: the appliance refused it")
  defp log(:failed), do: Logger.warning("exOS seed not delivered: no success reported, retrying")
  defp log(_), do: :ok
end
