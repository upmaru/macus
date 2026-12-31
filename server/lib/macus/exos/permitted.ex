defmodule Macus.ExOS.Permitted do
  @moduledoc """
  In which projects exOS lets an agent do something, by the policy that exOS
  reports (`Macus.ExOS.Policy`). It only tells the owner. exOS decides about
  each request itself.

  The rules are those of exOS (`lib/exos/policy.ex` there):

    * `look`, for a read: `ExOS.Policy.namespaces/3`. A project counts if the
      baseline and the owner grants both name it in a grant without limits, and
      no such grant asks for an approval. One that does counts whatever the others
      say, because nobody can approve a read.
    * `changes`, for a write: `ExOS.Policy.granted_namespaces/3`. Both documents
      name the project. Both must also let the owner approve that operation
      there (`ExOS.Policy.approver_namespaces/3`). exOS decides about the plan.

  A project counts only for all of the operations. An agent finds an operation
  in a search as soon as both documents name it, so a search result is no proof.
  """

  @typedoc "The agent, as exOS sees it."
  @type caller :: %{gateway: String.t(), principal: String.t(), target: String.t()}

  @doc "The projects of `policy` for all `operations`, while exOS has it in force."
  @spec projects(Macus.ExOS.Policy.t(), String.t(), caller(), [String.t(), ...]) :: [String.t()]
  def projects(%{status: "active", document: %{}} = policy, access, caller, operations) do
    layers = [policy.baseline, policy.document]

    operations
    |> Enum.map(&allowed(access, layers, caller, &1))
    |> common()
    |> Enum.sort()
  end

  def projects(_policy, _access, _caller, _operations), do: []

  defp allowed(access, layers, caller, operation) do
    covering =
      for layer <- layers,
          do: Enum.filter(layer["grants"], &covers?(access, &1, caller, operation))

    asking = for grant <- Enum.concat(covering), asks?(access, grant), do: grant
    grants = covering |> Enum.map(&named/1) |> common() |> MapSet.difference(named(asking))

    if access == "changes" do
      Enum.reduce(layers, grants, fn layer, allowed ->
        approvers =
          for entry <- Map.get(layer, "approvers", []),
              Macus.ExOS.Agent.owner_principal() in entry["principals"],
              caller.target in entry["targets"],
              operation in entry["operations"],
              do: entry

        MapSet.intersection(allowed, named(approvers))
      end)
    else
      grants
    end
  end

  defp covers?(access, grant, caller, operation) do
    names?(grant, caller) and caller.target in grant["targets"] and
      operation in grant["operations"] and (access != "look" or unlimited?(grant))
  end

  @doc "Whether `grant` names the agent, itself or among those that the owner may add."
  @spec names?(map(), %{
          :gateway => String.t(),
          :principal => String.t(),
          optional(atom()) => term()
        }) ::
          boolean()
  def names?(grant, %{principal: principal, gateway: gateway}) do
    principal in (grant["principals"] || []) or
      Enum.any?(grant["new_principals"] || [], fn new ->
        new["gateway"] == gateway and principal != new["prefix"] and
          String.starts_with?(principal, new["prefix"])
      end)
  end

  @doc "Whether exOS uses `grant` for a read, which consumes nothing."
  @spec unlimited?(map()) :: boolean()
  def unlimited?(grant), do: (grant["limits"] || %{}) == %{}

  @doc "Only restricted grants allow a read without approval. A change can be submitted either way."
  @spec asks?(String.t(), map()) :: boolean()
  def asks?("look", grant), do: grant["approval"] != "restricted"
  def asks?("changes", _grant), do: false

  defp named(grants), do: MapSet.new(Enum.flat_map(grants, &(&1["namespaces"] || [])))
  defp common(sets), do: Enum.reduce(sets, &MapSet.intersection/2)
end
