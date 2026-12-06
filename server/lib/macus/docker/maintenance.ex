defmodule Macus.Docker.Maintenance do
  @moduledoc false
  use GenServer

  alias Macus.Docker.{Mutations, Readiness}
  alias Opsmaru.Containers.Native
  alias Opsmaru.Containers.Nested.Target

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
        Native.reap(target, timeout: @timeout)
        Native.prune_images(target, timeout: @timeout)
      end)
    end

    schedule()
    {:noreply, readiness}
  end

  defp schedule, do: Process.send_after(self(), :maintain, @interval)
end
