defmodule Macus.ExOS.Baseline do
  @moduledoc """
  The baseline of exOS's policy (`exos-policy/1`): the most that any agent can
  ever get. The owner grants (`Macus.ExOS.OwnerGrants`) give each agent its part.

  `build/2` is a pure function of its values. The same projects and images in any
  order give the same bytes. `Macus.Store.ExOSBaselines` takes them from the
  store and chooses the revision, and `Macus.ExOS.BaselineDelivery` sends it.

  ## Whom it names

  The document belongs to the host, so its `target` is the host ID. Everything
  else names the target that agents use. The owner approves creates and reads the
  activity there, and reads the host's journal. No agent is named: the owner may
  add those of this gateway, one by one.

  ## What it allows

    * `reads`: the instance reads, in the agent projects.
    * `creates`: containers from the chosen versions of images, with the disk and
      the network of the appliance's default profile. The owner approves each one.

  Every other setting, device, network and host path is refused by exOS, because
  it is not listed. Without an agent project the lists are empty and nothing is
  allowed. Then the owner still sees how earlier requests ended.

  ## How much

  All containers of agents together may have the memory of the VM without 1 GiB,
  or half of it below 2 GiB, and three quarters of its data disk. One container
  may have as much, and as many CPUs as the VM. exOS refuses a create that does
  not state all three amounts.

  While exOS still has a higher limit from a larger VM in an owner grant,
  `limits` keeps it for one container. All of them together never get more than
  the present VM has.
  """

  alias Macus.ExOS.{Agent, Policy}

  @reads ~w(incus_instance_get incus_instance_list incus_instance_state_get)
  @create "incus_instance_create"
  @id ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @fingerprint ~r/\A[0-9a-f]{64}\z/
  @most 256
  @highest 9_007_199_254_740_991
  @mib 1_048_576
  @gib 1024 * @mib

  @enforce_keys [:bytes, :digest]
  defstruct @enforce_keys

  @typedoc "`digest` is exOS's name for the document. It covers exactly `bytes`."
  @type t :: %__MODULE__{bytes: binary(), digest: String.t()}

  @typedoc "The host ID, the target that agents use, and the gateway that signs for them."
  @type host :: %{host: String.t(), target: String.t(), gateway: String.t()}

  @typedoc "What the VM has. `disk_bytes` is the size of its data disk."
  @type vm :: %{cpus: pos_integer(), memory_bytes: pos_integer(), disk_bytes: pos_integer()}

  @typedoc "The most for one container: `cpu`, `memory_bytes` and `disk_bytes`."
  @type limits :: %{String.t() => pos_integer()}

  @doc """
  Builds the document of `revision` for the agent projects `projects` and the
  full fingerprints `images`. `limits` can be higher ones for one container
  than the VM gives. An error has the code that exOS would give.
  """
  @spec build(
          %{
            required(:host) => host(),
            required(:vm) => vm(),
            required(:projects) => [String.t()],
            required(:images) => [String.t()],
            optional(:limits) => limits()
          },
          pos_integer()
        ) :: {:ok, t()} | {:error, String.t()}
  def build(%{host: host, vm: vm, projects: projects, images: images} = values, revision) do
    projects = sorted(projects)
    images = sorted(images)

    with true <-
           (length(projects) <= @most and length(images) <= @most) || "policy_selector_limit",
         true <- revision in 1..@highest || "policy_malformed",
         true <- Enum.all?([host.host, host.target, host.gateway], &id?/1) || "policy_malformed",
         true <- Enum.all?(images, &(&1 =~ @fingerprint)) || "policy_malformed",
         {:ok, limits} <- limits(vm),
         one = Map.merge(limits, values[:limits] || %{}, fn _name, a, b -> max(a, b) end),
         {:ok, bytes} <-
           host |> document(limits, one, projects, images, revision) |> Policy.checked() do
      hash = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      {:ok, %__MODULE__{bytes: bytes, digest: "sha256:" <> hash}}
    else
      {:error, {:not_sent, code}} -> {:error, code}
      {:error, code} -> {:error, code}
      code -> {:error, code}
    end
  end

  defp sorted(names), do: names |> Enum.uniq() |> Enum.sort()
  defp id?(id), do: is_binary(id) and id =~ @id

  @doc "What one container may have in this VM, by the names of exOS."
  @spec limits(vm()) :: {:ok, limits()} | {:error, String.t()}
  def limits(%{cpus: cpus, memory_bytes: memory, disk_bytes: disk})
      when cpus in 1..@highest and memory in 2..@highest and disk in 2..@highest do
    memory = if memory < 2 * @gib, do: div(memory, 2), else: memory - @gib
    {:ok, %{"cpu" => cpus, "memory_bytes" => memory, "disk_bytes" => div(disk * 3, 4)}}
  end

  def limits(_vm), do: {:error, "policy_malformed"}

  defp document(host, limits, one, projects, images, revision) do
    owner = %{"principals" => [Agent.owner_principal()]}

    capacity = %{
      "target" => host.target,
      "keep_free_memory_bytes" => 512 * @mib,
      "keep_free_disk_bytes" => 4 * @gib
    }

    %{
      "format" => "exos-policy/1",
      "kind" => "baseline",
      "issuer" => "macus",
      "target" => host.host,
      "revision" => revision,
      "owners" => owner["principals"],
      "capacity" => [Map.merge(capacity, Map.delete(limits, "cpu"))],
      "grants" => [reads(host, projects), creates(host, one, projects, images)],
      "approvers" => [
        Map.merge(owner, %{
          "targets" => [host.target],
          "operations" => [@create],
          "namespaces" => projects
        })
      ],
      "operator_readers" => [
        Map.put(owner, "targets", Enum.uniq([host.target, host.host]))
      ]
    }
  end

  # exOS uses no grant with limits for a read, and none that asks for an approval.
  defp reads(host, projects) do
    Map.merge(any_agent(host, projects), %{
      "id" => "reads",
      "operations" => @reads,
      "approval" => "restricted"
    })
  end

  defp creates(host, limits, projects, images) do
    Map.merge(any_agent(host, projects), %{
      "id" => "creates",
      "operations" => [@create],
      "approval" => "always",
      "limits" => limits,
      "images" => images,
      "image_remotes" => ["local"],
      "instance_types" => ["container"],
      "profiles" => ["default"],
      "networks" => ["incusbr0"],
      "device_types" => ["disk", "nic"],
      "config_keys" => ["limits.cpu", "limits.memory"]
    })
  end

  defp any_agent(host, projects) do
    %{
      "principals" => [],
      "new_principals" => [%{"gateway" => host.gateway, "prefix" => "agent:"}],
      "targets" => [host.target],
      "namespaces" => projects
    }
  end
end
