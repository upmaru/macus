defmodule Macus.TestSupport.PlannedCreates do
  @moduledoc """
  Creates that agents could ask for, and a scripted Incus for the real planner of
  opsmaru_incus. Nothing is created, and no real Incus takes part.

  The tests call the planner themselves with what `start!/2` gives them. This
  module does not, because `Macus.Incus.Evidence` counts the calls of compiled
  modules as calls that Macus makes, and Macus never plans a create.

  Each case has the profile `default` of the agent project and a request.
  `:refused` says which fields of the baseline's grant for creates refuse it, as
  design decision 2 of `deliver-exos-baseline` names them, with the values that are
  not listed. `:disk` is the size that the plan states for the disk, and `nil` if
  it is not known. Without either, the create fits and has the disk of the profile.
  """

  alias Macus.TestSupport.IncusBackend
  alias Opsmaru.Incus.{Connection, Context}

  @gib 1_073_741_824
  @listed String.duplicate("a1", 32)
  @other String.duplicate("b2", 32)
  @owner {:macus, "planned-creates"}

  @root %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"}
  @nic %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
  @profile %{"config" => %{}, "devices" => %{"root" => @root, "eth0" => @nic}}
  @unsized %{"root" => Map.delete(@root, "size"), "eth0" => @nic}
  @input %{
    "project" => "agents",
    "name" => "web",
    "image" => %{"alias" => "debian/13"},
    "config" => %{"limits.cpu" => "2", "limits.memory" => "1GiB"},
    "start" => true
  }

  @doc "The fingerprint that the baseline has to list."
  def listed, do: @listed

  @doc "`{name, case}` for each create, the ones that fit first."
  def cases do
    [
      {"the appliance's profile", %{}},
      {"a disk of its own size",
       %{input: device("root", %{@root | "size" => "10GiB"}), disk: 10 * @gib}},
      {"a size in the request for a profile without one",
       %{profile: profile(%{}, @unsized), input: device("root", @root)}},
      {"a profile without the size of the disk",
       %{profile: profile(%{}, @unsized), disk: nil, refused: %{limits: ["disk_bytes"]}}},
      {"an empty profile",
       %{profile: profile(%{}, %{}), disk: nil, refused: %{limits: ["disk_bytes"]}}},
      {"a profile with another key",
       %{
         profile: profile(%{"security.nesting" => "true"}, @profile["devices"]),
         refused: %{config_keys: ["security.nesting"]}
       }},
      {"no limits", %{input: %{"config" => %{}}, refused: %{limits: ["cpu", "memory_bytes"]}}},
      {"more CPUs than the VM has",
       %{input: config("limits.cpu", "5"), refused: %{limits: ["cpu"]}}},
      {"more memory than all containers may have",
       %{input: config("limits.memory", "4GiB"), refused: %{limits: ["memory_bytes"]}}},
      {"a disk in the profile that is too large",
       %{
         profile: profile(%{}, %{"root" => %{@root | "size" => "25GiB"}, "eth0" => @nic}),
         disk: 25 * @gib,
         refused: %{limits: ["disk_bytes"]}
       }},
      {"a disk in the request that is too large",
       %{
         input: device("root", %{@root | "size" => "25GiB"}),
         disk: 25 * @gib,
         refused: %{limits: ["disk_bytes"]}
       }},
      {"a virtual machine",
       %{
         input: %{"type" => "virtual-machine"},
         disk: nil,
         refused: %{instance_types: ["virtual-machine"], limits: ["disk_bytes"]}
       }},
      {"a host path",
       %{
         input: device("data", %{"type" => "disk", "source" => "/srv", "path" => "/srv"}),
         refused: %{host_paths: ["/srv"]}
       }},
      {"another network",
       %{
         input: device("eth0", %{@nic | "network" => "other0"}),
         refused: %{networks: ["other0"]}
       }},
      {"an alias that was moved to another image",
       %{alias: @other, refused: %{images: [@other]}}},
      {"another project",
       %{input: %{"project" => "default"}, refused: %{namespaces: ["default"]}}}
    ]
  end

  defp profile(config, devices), do: %{"config" => config, "devices" => devices}
  defp device(name, device), do: %{"devices" => %{name => device}}
  defp config(key, value), do: %{"config" => Map.put(@input["config"], key, value)}

  @doc "The size that the plan of `case` states for the disk, or `nil`."
  def disk(case), do: Map.get(case, :disk, 2 * @gib)

  @doc "The fields that refuse `case`."
  def refused(case), do: Map.get(case, :refused, %{})

  @doc """
  Starts the scripted Incus of `case` with a socket in the private directory
  `root`. Returns the input and the options for `InstancePlan.prepare/2`.
  """
  def start!(root, case) do
    socket = Path.join(root, "incus-#{System.unique_integer([:positive])}.sock")
    type = get_in(case, [:input, "type"]) || "container"
    fingerprint = Map.get(case, :alias, @listed)
    profile = Map.get(case, :profile, @profile)

    script = fn
      %{method: "GET", path: "/1.0/images/aliases/" <> _} ->
        {:sync, %{"name" => "debian/13", "target" => fingerprint, "type" => type}}

      %{method: "GET", path: "/1.0/images/" <> ^fingerprint} ->
        {:sync, %{"fingerprint" => fingerprint, "type" => type, "profiles" => ["default"]}}

      %{method: "GET", path: "/1.0/profiles/default"} ->
        {:sync, Map.put(profile, "name", "default")}

      _ ->
        nil
    end

    IncusBackend.start!(socket, self(), script: script)

    {Map.merge(@input, Map.get(case, :input, %{})),
     [host: __MODULE__, caller: socket, scopes: ["incus.write"]]}
  end

  @doc "The input and the options for a create in `project` of the Incus of `client`."
  def in_project(client, project) do
    {%{@input | "project" => project},
     [host: __MODULE__, caller: client, scopes: ["incus.write"]]}
  end

  # The callbacks of the planner's host.

  @doc false
  def binding(%Opsmaru.Incus{} = client, "incus_instance_create"),
    do: {:ok, client.connection, client.context}

  def binding(socket, "incus_instance_create") do
    context = Context.new!(owner: @owner, identity: "agent:claude", ready?: fn -> true end)
    {:ok, Connection.unix!(socket, owner: @owner), context}
  end

  @doc false
  def authorize(_caller, "incus_instance_create", _input), do: :ok

  @doc """
  What `effects` use and `grant` does not list, by the rules of exOS
  (`violations/2` in its `lib/exos/policy/grant.ex`). The opt-in script
  `check-exos-policy.exs` compares this with exOS's own answer.
  """
  def violations(effects, grant) do
    used = [
      namespaces: [effects["project"]],
      images: [effects["image"]["fingerprint"]],
      image_remotes: [effects["image"]["remote"]],
      profiles: effects["profiles"],
      networks: effects["networks"],
      instance_types: [effects["instance_type"]],
      config_keys: Enum.map(effects["config"], & &1["key"]),
      device_types: Enum.map(effects["devices"], & &1["type"]),
      host_paths: for(%{"host_path" => "" <> path} <- effects["devices"], do: path)
    ]

    unlisted =
      for {field, values} <- used,
          rest = Enum.uniq(values) -- Map.get(grant, Atom.to_string(field), []),
          rest != [],
          into: %{},
          do: {field, rest}

    caps = grant["limits"]
    amounts = effects["limits"]

    # A cap without a stated amount refuses too, and so does an amount without a cap.
    case for name <- Enum.uniq(Map.keys(caps) ++ Map.keys(amounts)),
             not (is_integer(amounts[name]) and is_integer(caps[name]) and
                    amounts[name] in 1..caps[name]//1),
             do: name do
      [] -> unlisted
      names -> Map.put(unlisted, :limits, Enum.sort(names))
    end
  end
end
