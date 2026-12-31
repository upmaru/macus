defmodule Macus.ExOS.PlannedCreatesTest do
  # Design decision 2 of `deliver-exos-baseline`: what a create in an agent
  # project needs, by the planner that exOS uses too.
  use ExUnit.Case, async: true

  alias Macus.ExOS.Baseline
  alias Macus.TestSupport.PlannedCreates
  alias Opsmaru.Incus.Operations.InstancePlan

  @gib 1_073_741_824

  setup do
    # A socket path has to be short.
    root = Path.join("/private/tmp", "macus-plan-#{System.unique_integer([:positive])}")
    File.mkdir!(root)
    File.chmod!(root, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)

    {:ok, baseline} =
      Baseline.build(
        %{
          host: %{host: "vz", target: "vz-1", gateway: "macus"},
          vm: %{cpus: 4, memory_bytes: 4 * @gib, disk_bytes: 32 * @gib},
          projects: ["agents"],
          images: [PlannedCreates.listed()]
        },
        1
      )

    [_, creates] = Jason.decode!(baseline.bytes)["grants"]
    %{root: root, creates: creates}
  end

  for {name, _} <- PlannedCreates.cases() do
    test "#{name}: the baseline refuses exactly what the design names", ctx do
      {_, planned} = List.keyfind(PlannedCreates.cases(), unquote(name), 0)
      effects = effects!(ctx.root, planned)

      # opsmaru_incus 0.2.13 states no disk, so exOS would refuse each of these for
      # `disk_bytes` alone. Once a release states it, this line fails. Then turn it
      # around: the cases already say what each disk does.
      refute PlannedCreates.states_disk?(effects)

      assert PlannedCreates.violations(effects, ctx.creates) ==
               PlannedCreates.refused(planned, false)
    end
  end

  test "the profile's disk and network are in the effects although the agent names neither",
       ctx do
    effects = effects!(ctx.root, %{})
    assert effects["profiles"] == ["default"]
    assert effects["networks"] == ["incusbr0"]
    assert [%{"type" => "nic"}, %{"type" => "disk"}] = effects["devices"]
    assert Enum.all?(effects["config"] ++ effects["devices"], &(&1["restricted"] == false))
    assert effects["limits"] == %{"cpu" => 2, "memory_bytes" => @gib}
  end

  defp effects!(root, planned) do
    {input, opts} = PlannedCreates.start!(root, planned)
    assert {:ok, %{"effects" => effects}} = InstancePlan.prepare(input, opts)
    effects
  end
end
