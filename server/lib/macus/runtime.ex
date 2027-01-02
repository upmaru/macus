defmodule Macus.Runtime do
  @moduledoc """
  Private Swift runtime API boundary. Lifecycle, configuration, health,
  appliance upgrade and backups use `runtime.sock`; VM ownership and
  implementation remain entirely in Swift.
  """

  alias Macus.Runtime.{Client, Response}

  for endpoint <- [:status, :capabilities, :health, :config, :progress] do
    path = "/runtime/#{endpoint}"

    def unquote(endpoint)(client, opts \\ []),
      do: Client.request(client, "GET", unquote(path), "", opts)
  end

  @doc """
  Whether the daemon says that the runtime is stopped. A request that fails does not
  mean that, because it also happens during a start or an upgrade.
  """
  @spec stopped?(Client.t(), pos_integer()) :: boolean()
  def stopped?(client, timeout_ms) do
    with {:ok, %Response{status: 200, body: body}} <- status(client, timeout_ms: timeout_ms),
         {:ok, %{"state" => "stopped"}} <- Jason.decode(body) do
      true
    else
      _ -> false
    end
  end

  def create(client, config, opts \\ []),
    do: json(client, "POST", "/runtime/create", config, opts)

  def update(client, config, opts \\ []),
    do: json(client, "PUT", "/runtime/config", config, opts)

  def start(client, budget \\ nil, opts \\ [])
  def start(client, nil, opts), do: Client.request(client, "POST", "/runtime/start", "", opts)
  def start(client, budget, opts), do: json(client, "POST", "/runtime/start", budget, opts)

  def stop(client, payload \\ nil, opts \\ [])
  def stop(client, nil, opts), do: Client.request(client, "POST", "/runtime/stop", "", opts)
  def stop(client, payload, opts), do: json(client, "POST", "/runtime/stop", payload, opts)

  def restart(client, opts \\ []),
    do: Client.request(client, "POST", "/runtime/restart", "", opts)

  def delete(client, payload, opts \\ []),
    do: json(client, "DELETE", "/runtime", payload, opts)

  def upgrade_plan(client, opts \\ []),
    do: Client.request(client, "POST", "/runtime/upgrade/plan", "", opts)

  def upgrade(client, payload, opts \\ []),
    do: json(client, "POST", "/runtime/upgrade", payload, opts)

  def rollback(client, payload, opts \\ []),
    do: json(client, "POST", "/runtime/upgrade/rollback", payload, opts)

  def backups(client, opts \\ []),
    do: Client.request(client, "GET", "/runtime/backups", "", opts)

  def prune_backup(client, payload, opts \\ []),
    do: json(client, "POST", "/runtime/backups/prune", payload, opts)

  @doc """
  Gives the appliance its exOS seed, as built by `Macus.ExOS.Seed`. The
  appliance does nothing if it has this seed, and otherwise restarts exOS.
  """
  def deliver_exos_seed(client, seed, opts \\ []) when is_binary(seed),
    do: Client.request(client, "PUT", "/exos/seed", seed, opts)

  @doc """
  The full report of what exOS can use in Incus, asked for at this moment. It
  names projects and a certificate, so no public route may pass it on.
  """
  def exos_incus_access(client, opts \\ []),
    do: Client.request(client, "GET", "/exos/incus-access", "", opts)

  @doc """
  Gives the appliance the signed list of agent projects, as signed by
  `Macus.Incus.Access.List`. It answers with the full report.
  """
  def deliver_incus_access(client, list, opts \\ []) when is_binary(list),
    do: Client.request(client, "PUT", "/exos/incus-access", list, opts)

  @doc """
  The baseline on the appliance and exOS's report about it, at this moment. The
  `state` in the answer counts, not its status code.
  """
  def exos_policy(client, opts \\ []),
    do: Client.request(client, "GET", "/exos/policy", "", opts)

  @doc """
  Gives the appliance the baseline of exOS's policy, as built by
  `Macus.ExOS.Baseline`. Only `installed` with the hash of these bytes means that
  it is there. It names projects, so no public route may pass it on.
  """
  def deliver_exos_policy(client, baseline, opts \\ []) when is_binary(baseline),
    do: Client.request(client, "PUT", "/exos/policy", baseline, opts)

  defp json(client, method, path, payload, opts) do
    case Jason.encode(payload) do
      {:ok, body} ->
        Client.request(client, method, path, body, opts)

      {:error, _} ->
        {:error, %Macus.Runtime.Error{code: :invalid_request, outcome: :not_dispatched}}
    end
  end
end
