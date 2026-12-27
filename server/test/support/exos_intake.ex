defmodule Macus.TestSupport.ExOSIntake do
  @moduledoc """
  The rules by which exOS takes in an execution, as a handler for
  `Macus.TestSupport.ExOSRouter`, written from exOS's intake documentation.

  It offers one read and one write. A caller may submit only with
  `executions.submit` and `executions.read`. An operation whose own scope is
  missing is unknown to it, and a write needs `executions.mutate` before its
  approval can be asked for. `submitted` is told of every execution that
  got through.
  """

  @operations %{
    "incus_instance_list" => {:read, "incus.read"},
    "incus_instance_create" => {:write, "incus.write"}
  }

  def handler(submitted) do
    fn
      %{method: "POST", path: "/executions"} = request -> submit(request, submitted)
      _request -> {200, [], "{}"}
    end
  end

  defp submit(%{claims: %{"scopes" => scopes, "api_version" => "1"}, body: body}, submitted) do
    %{"steps" => [%{"operation_id" => operation}]} = Jason.decode!(body)
    {kind, scope} = Map.get(@operations, operation, {:unknown, nil})

    cond do
      ["executions.read", "executions.submit"] -- scopes != [] ->
        error(403, "execution_forbidden")

      scope not in scopes ->
        error(404, "unavailable")

      kind == :write and "executions.mutate" not in scopes ->
        error(403, "approval_required")

      true ->
        send(submitted, {:submitted, operation})
        {202, [], ~s({"stage":"recorded"})}
    end
  end

  defp submit(_request, _submitted), do: error(400, "unsupported_execution_api")

  defp error(status, code), do: {status, [], Jason.encode!(%{"error" => %{"code" => code}})}
end
