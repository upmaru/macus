defmodule Macus.ExOS.BaselineDelivery do
  @moduledoc """
  Keeps the baseline of exOS's policy on the appliance equal to the one of this
  Mac.

  `Macus.ExOS.SeedDelivery` calls `bring_in_line/1` at each of its checks, once
  it has compared the host of the data disk and before it sends a seed. So this
  has no process, interval or host check of its own, and the baseline comes
  before the seed.

  One call reads what the appliance has and what exOS says about it, and gives
  both to `Macus.Store.ExOSBaselines.reconcile/3`. That records it and says
  whether something has to be sent. At most one baseline is sent, and never
  again after an unclear answer: the next call reads the state first.

  Only the `state` of an answer counts, and not its status code. `unsupported`
  comes with 200 too. Then nothing is recorded or sent, and the seed goes to the
  appliance as before.

  Once exOS uses a new baseline, `Macus.ExOS.OwnerGrantsDelivery` is told,
  because the owner grants for new things wait for it. `Macus.Incus.Images` is told
  each time which versions of images exOS allows, because their names wait for that.

  The size of the VM comes from its configuration. That can only change while the
  VM is off, and the daemon answers here only while it runs.

  `registered/1` and `look/3` are for what the owner is told
  (`Macus.ExOS.Baseline.Status`). They change nothing.

  The baseline and the report name projects or come from the VM. Neither they nor
  a part of them is logged. A reason of exOS is logged only if it is a known one.
  """

  require Logger

  alias Macus.{Configuration, Runtime, Store}
  alias Macus.ExOS.{Baseline, Identity, OwnerGrantsDelivery}
  alias Macus.Incus.Images
  alias Macus.Runtime.{Client, Response}
  alias Macus.Store.ExOSBaselines

  # Longer than the daemon waits for the VM. It asks for the state before it
  # sends a baseline, 30 s for each.
  @timeout 75_000
  @status_timeout 3_000
  @mib 1_048_576
  @gib 1024 * @mib
  @sha256 ~r/\A[0-9a-f]{64}\z/

  @typedoc """
    * `:active`: exOS uses the present baseline.
    * `:stored`: the appliance has it, but exOS has not said that it uses it.
    * `:delivered`: it was sent now and is stored.
    * `{:refused, reason}`: exOS did not take it, and a higher revision is no help.
    * `:unsupported`: this appliance takes none.
    * `:not_ready`: there was no answer about the state, and nothing was sent.
    * `:failed`: it is not known whether the baseline is there.
  """
  @type outcome ::
          :active
          | :stored
          | :delivered
          | {:refused, String.t()}
          | :unsupported
          | :not_ready
          | :failed

  @typedoc """
  The client of the process that delivers, and since when its checks have found the same:
  `{word, monotonic ms}` with `active`, `waiting`, `refused`, `unsupported`, `unknown` or
  `off`. It is nil before the first check.
  """
  @type registered :: %{client: Client.t(), seen: {String.t(), integer()} | nil}

  @doc "`bring_in_line/2` for the served state, as `Macus.ExOS.SeedDelivery` calls it."
  @spec bring_in_line(Client.t()) :: outcome()
  def bring_in_line(client) do
    case Macus.Auth.owner() do
      {:ok, state, _uid} -> bring_in_line(state, client)
      :error -> :failed
    end
  end

  @doc "Compares once and sends the baseline if the appliance does not have it."
  @spec bring_in_line(Configuration.t(), Client.t()) :: outcome()
  def bring_in_line(state, client) do
    with {:ok, found} <- found(client),
         {:ok, vm} <- vm(client),
         {:ok, host} <- Identity.names(state),
         # Read first. A version that comes in between is then not taken for a listed one.
         images when is_list(images) <- Store.run(state, &ExOSBaselines.images/0),
         {:ok, step} <-
           Store.run(state, fn -> ExOSBaselines.reconcile(host, vm, found) end) do
      if step in [:active, :activated], do: Images.listed(state, images)

      case step do
        {:send, bytes} ->
          deliver(client, bytes)

        :activated ->
          OwnerGrantsDelivery.compare(state)
          :active

        outcome ->
          outcome
      end
    else
      outcome when outcome in [:unsupported, :not_ready] -> outcome
      _ -> :failed
    end
  end

  @doc """
  Whether a seed may follow. exOS starts with the seed, so the seed waits while
  another try can still bring the baseline there first. It does not wait for a
  baseline that this appliance or exOS does not take.
  """
  @spec seed_may_follow?(outcome() | nil) :: boolean()
  def seed_may_follow?(outcome), do: outcome not in [:not_ready, :failed]

  # `Macus.ExOS.SeedDelivery` makes the checks, so the entry belongs to its process.
  defp key(dir), do: {__MODULE__, dir}

  @doc "What the process that delivers says about itself, or nil without one. Does not wait."
  @spec registered(Configuration.t()) :: registered() | nil
  def registered(state) do
    case Registry.lookup(Store.registry(), key(Configuration.gateway_dir(state))) do
      [{_pid, registered}] -> registered
      [] -> nil
    end
  end

  @doc false
  # The calling process delivers for the state with the gateway directory `dir`.
  def register(dir, client) do
    {:ok, _} = Registry.register(Store.registry(), key(dir), %{client: client, seen: nil})
    :ok
  end

  @doc false
  # Keeps the time of a word that stays. A stopped runtime is no reason to wait for exOS, so
  # the time begins again with its start.
  def saw(dir, client, outcome) do
    word = word(outcome, client)

    Registry.update_value(Store.registry(), key(dir), fn
      %{seen: {^word, _since}} = value -> value
      value -> %{value | seen: {word, System.monotonic_time(:millisecond)}}
    end)

    :ok
  end

  defp word(:active, _client), do: "active"
  defp word({:refused, _reason}, _client), do: "refused"
  defp word(:unsupported, _client), do: "unsupported"
  defp word(outcome, _client) when outcome in [:stored, :delivered, :failed], do: "waiting"

  defp word(outcome, client) when outcome in [nil, :not_ready],
    do: if(Runtime.stopped?(client, @status_timeout), do: "off", else: "unknown")

  @doc """
  What exOS says now about the baseline that Macus made last
  (`Macus.Store.ExOSBaselines.judge/2`). Waits `timeout` ms for each of two answers at most
  and records and sends nothing. `:unknown` means that there was none that says it. The
  caller has to know that the host of the data disk is verified. Runs in its
  `Macus.Store.run/2`.
  """
  @spec look(Configuration.t(), Client.t(), pos_integer()) ::
          :active | :waiting | {:refused, String.t()} | :unsupported | :off | :unknown
  def look(state, client, timeout) do
    with {:ok, found} <- found(client, timeout),
         {:ok, %{host: host}} <- Identity.names(state) do
      ExOSBaselines.judge(host, found)
    else
      :unsupported -> :unsupported
      _ -> if Runtime.stopped?(client, timeout), do: :off, else: :unknown
    end
  end

  defp found(client, timeout \\ @timeout) do
    case client |> Runtime.exos_policy(timeout_ms: timeout) |> answer() do
      :unclear -> :not_ready
      found -> found
    end
  end

  defp deliver(client, bytes) do
    sha256 = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    case client |> Runtime.deliver_exos_policy(bytes, timeout_ms: @timeout) |> answer() do
      {:ok, %{sha256: ^sha256}} -> :delivered
      :unsupported -> :unsupported
      _ -> :failed
    end
  end

  # A daemon without the route takes no baseline either.
  defp answer({:ok, %Response{status: 404}}), do: :unsupported

  defp answer({:ok, %Response{status: 200, body: body}}) do
    case Jason.decode(body) do
      {:ok, %{"state" => "unsupported"}} ->
        :unsupported

      {:ok, %{"state" => "missing", "sha256" => nil} = found} ->
        {:ok, %{sha256: nil, report: found["report"]}}

      {:ok, %{"state" => "installed", "sha256" => sha256} = found} when is_binary(sha256) ->
        if sha256 =~ @sha256,
          do: {:ok, %{sha256: sha256, report: found["report"]}},
          else: :unclear

      _ ->
        :unclear
    end
  end

  defp answer(_), do: :unclear

  @spec vm(Client.t()) :: {:ok, Baseline.vm()} | :not_ready
  defp vm(client) do
    with {:ok, %Response{status: 200, body: body}} <- Runtime.config(client),
         {:ok, %{"cpu_count" => cpus, "memory_mib" => memory, "data_disk_gib" => disk}}
         when is_integer(cpus) and is_integer(memory) and is_integer(disk) <- Jason.decode(body) do
      {:ok, %{cpus: cpus, memory_bytes: memory * @mib, disk_bytes: disk * @gib}}
    else
      _ -> :not_ready
    end
  end

  @doc "Logs an outcome that differs from the one before, without a name or a text of the VM."
  @spec log(outcome() | nil) :: :ok
  def log(:delivered), do: Logger.info("Baseline for exOS delivered to the appliance")
  def log(:active), do: Logger.info("exOS uses the present baseline")

  def log({:refused, reason}), do: Logger.warning("exOS refused the baseline (#{reason})")

  def log(:failed),
    do: Logger.warning("Baseline for exOS not delivered: no success reported, retrying")

  def log(_outcome), do: :ok
end
