defmodule Macus.Incus.Usage do
  @moduledoc """
  How much the instances in some projects may use together, counted as exOS counts it
  for the limits of the baseline (`lib/exos/providers/usage.ex` there):

    * Memory of each instance that is not stopped, and the disk of each one.
    * Each amount is the limit of the instance, and not what it uses at the moment.
    * An instance without all three limits is in no amount. It counts as `unlimited`.

  It only tells the owner. exOS counts again at each create.
  """

  alias Macus.Configuration
  alias Macus.Incus.Profile
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Model, Response}
  alias Opsmaru.Incus.Operations.InstancePlan

  @request_ms 3_000
  # Incus's status code of a stopped instance.
  @stopped 102

  @type t :: %{
          memory_bytes: non_neg_integer(),
          disk_bytes: non_neg_integer(),
          unlimited: non_neg_integer()
        }

  @doc "Asks the owner's Incus once. Anything that Macus cannot read makes it `:unknown`."
  @spec read(Configuration.t(), non_neg_integer(), [String.t()]) :: {:ok, t()} | :unknown
  def read(_state, _uid, []), do: {:ok, %{memory_bytes: 0, disk_bytes: 0, unlimited: 0}}

  def read(state, uid, projects) do
    with {:ok, client} <- Profile.connect(state, uid, @request_ms),
         {:ok, %Response{metadata: instances}} when is_list(instances) <-
           Incus.call(client, "GetInstancesAllProjects", %{"instance_type" => ""}),
         instances = Enum.map(instances, &data/1),
         true <- Enum.all?(instances, &readable?/1) do
      {:ok, count(for %{"project" => name} = one <- instances, name in projects, do: one)}
    else
      _ -> :unknown
    end
  end

  defp data(%Model{data: data}), do: data
  defp data(data), do: data

  defp readable?(%{
         "project" => project,
         "status_code" => code,
         "expanded_config" => %{},
         "expanded_devices" => %{}
       }),
       do: is_binary(project) and is_integer(code)

  defp readable?(_instance), do: false

  defp count(instances) do
    Enum.reduce(instances, %{memory_bytes: 0, disk_bytes: 0, unlimited: 0}, fn one, sum ->
      case InstancePlan.limits(one) do
        %{"cpu" => cpu, "memory_bytes" => memory, "disk_bytes" => disk}
        when is_integer(cpu) and is_integer(memory) and is_integer(disk) ->
          memory = if one["status_code"] == @stopped, do: 0, else: memory

          %{
            sum
            | memory_bytes: sum.memory_bytes + memory,
              disk_bytes: sum.disk_bytes + disk
          }

        _ ->
          %{sum | unlimited: sum.unlimited + 1}
      end
    end)
  end
end
