defmodule Macus.Docker.Maintenance do
  @moduledoc false
  use GenServer
  require Logger

  alias Macus.Docker.{Mutations, Readiness}
  alias Opsmaru.Containers.Native
  alias Opsmaru.Containers.Nested.Target
  alias Opsmaru.Incus.Error

  @interval 60_000
  @timeout 10_000

  def start_link(options),
    do: GenServer.start_link(__MODULE__, Keyword.get(options, :readiness, Readiness))

  @impl true
  def init(state) do
    schedule()
    {:ok, state}
  end

  @impl true
  def handle_info(:maintain, readiness) do
    with {:ok, %{target: %Target{native: %Native.Target{}} = target}} <-
           Readiness.check(readiness) do
      Mutations.run(50, fn _ ->
        Native.reap(target, timeout: @timeout) |> report_failure("stopped container cleanup")
        Native.prune_images(target, timeout: @timeout) |> report_failure("unused image cleanup")
      end)
    end

    schedule()
    {:noreply, readiness}
  end

  defp report_failure({:ok, _}, _operation), do: :ok

  defp report_failure({:error, reason}, operation) do
    Logger.warning("Macus native Docker #{operation} failed (#{failure_kind(reason)})")
  end

  # Only log the structured Incus classification and status. Responses can
  # carry guest paths, URLs and request details.
  defp failure_kind(%Error{kind: kind, http_status: status}) when is_atom(kind) do
    if status in 100..599, do: "#{kind}, HTTP #{status}", else: Atom.to_string(kind)
  end

  defp failure_kind(reason) when reason in [:deadline, :invalid_native_target],
    do: Atom.to_string(reason)

  defp failure_kind(_), do: "backend error"

  defp schedule, do: Process.send_after(self(), :maintain, @interval)
end
