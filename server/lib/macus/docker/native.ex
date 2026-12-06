defmodule Macus.Docker.Native do
  @moduledoc false
  # The fixed workload project has its own profile and images. The bridge
  # and pool are the same ones the Macus guest preseed creates.
  require Logger

  alias Macus.Docker.Engine
  alias Opsmaru.Containers.Native.Target
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Model, Operation, Response, Server}

  @project "macus-containers"
  @project_ref %{"name" => @project}
  @owner_key "user.macus.docker.native"
  @profile_ref %{"name" => "default"}
  @project_config %{
    "features.images" => "true",
    "features.profiles" => "true",
    "features.storage.volumes" => "true",
    "features.networks" => "false",
    @owner_key => "true"
  }
  @root %{"type" => "disk", "path" => "/", "pool" => "default"}
  @nic %{"type" => "nic", "network" => "incusbr0"}

  # Verify the installed shim once without probing Incus. The target's
  # discovery will be replaced with the live connection before it is used.
  def prepare(config, path) do
    {connection, context} = Engine.connection(config)
    client = %Incus{connection: connection, context: context, server: %Server{}}

    case path && Target.new(Incus.project(client, @project), %{"aarch64" => path}) do
      {:ok, target} ->
        target

      error ->
        Logger.info("Macus native Docker unavailable: #{inspect(error || :no_init_shim)}")
        nil
    end
  end

  def ensure(base, nil), do: without_shim(base)

  def ensure(base, %Target{} = template) do
    client = Incus.project(base, @project)

    with true <- Incus.has_extension?(base, "instance_oci"),
         :ok <- ensure_project(base),
         :ok <- ensure_profile(client) do
      {:ok, with_client(template, client)}
    else
      false ->
        {:ok, nil}

      {:error, :project_foreign} ->
        Logger.warning(
          "Macus native Docker unavailable: project #{@project} is not owned by Macus"
        )

        {:ok, nil}

      error ->
        Logger.warning("Macus native Docker setup unavailable: #{inspect(error)}")
        {:error, :native_engine_not_ready}
    end
  end

  def observe(base, nil), do: without_shim(base)

  def observe(base, %Target{} = template) do
    client = Incus.project(base, @project)

    with true <- Incus.has_extension?(base, "instance_oci"),
         :ok <- project(base),
         {:ok, _profile, _etag, true} <- profile(client) do
      {:ok, with_client(template, client)}
    else
      false -> {:ok, nil}
      {:error, reason} when reason in [:project_missing, :project_foreign] -> {:ok, nil}
      # Never skip cross-engine checks when an owned project might already
      # hold native containers, even when its profile cannot be read.
      _ -> {:error, :native_engine_not_ready}
    end
  end

  # A nested-only target would skip the native names. Check ownership even
  # when no native target can be constructed from the installed shim.
  defp without_shim(base) do
    case project(base) do
      {:error, reason} when reason in [:project_missing, :project_foreign] -> {:ok, nil}
      :ok -> {:error, :native_shim_unavailable}
      {:error, :project_not_configured} -> {:error, :native_shim_unavailable}
      _ -> {:error, :native_engine_not_ready}
    end
  end

  defp with_client(template, client) do
    %{template | client: %{client | connection: %{client.connection | request_context: nil}}}
  end

  defp ensure_project(base) do
    case project(base) do
      {:error, :project_missing} ->
        result =
          Incus.call(base, "CreateProject", %{},
            body: %{
              "name" => @project,
              "description" => "Macus native Docker containers",
              "config" => @project_config
            }
          )

        observe_write(base, result, fn -> project(base) end)

      result ->
        result
    end
  end

  defp project(base) do
    case Incus.call(base, "GetProject", @project_ref) do
      {:ok, %Response{metadata: %Model{data: %{"name" => @project, "config" => config}}}}
      when is_map(config) ->
        cond do
          config[@owner_key] != "true" ->
            {:error, :project_foreign}

          Map.take(config, Map.keys(@project_config)) != @project_config ->
            {:error, :project_not_configured}

          true ->
            :ok
        end

      {:error, %Error{http_status: 404}} ->
        {:error, :project_missing}

      _ ->
        {:error, :project_unavailable}
    end
  end

  defp ensure_profile(client, attempts \\ 3) do
    case profile(client) do
      {:ok, _body, _etag, true} ->
        :ok

      {:ok, body, etag, false} when is_binary(etag) and etag != "" ->
        case Incus.call(client, "UpdateProfile", @profile_ref, body: body, etag: etag) do
          {:error, %Error{http_status: 412}} when attempts > 1 ->
            ensure_profile(client, attempts - 1)

          result ->
            observe_write(client, result, fn ->
              case profile(client) do
                {:ok, _body, _etag, true} -> :ok
                _ -> {:error, :profile_update_unconfirmed}
              end
            end)
        end

      {:ok, _body, _etag, false} ->
        {:error, :profile_missing_etag}

      {:error, _} = error ->
        error
    end
  end

  defp profile(client) do
    with {:ok, %Response{metadata: model, etag: etag}} <-
           Incus.call(client, "GetProfile", @profile_ref),
         {:ok, %Model{data: %{"devices" => devices} = body}} <- Model.writable(model),
         true <-
           is_map(devices) and compatible?(devices, "root", @root) and
             compatible?(devices, "eth0", @nic) do
      desired =
        devices
        |> Map.put_new("root", Map.put(@root, "size", "1GiB"))
        |> Map.put_new("eth0", @nic)

      {:ok, Map.put(body, "devices", desired), etag, desired == devices}
    else
      _ -> {:error, :profile_unavailable_or_conflicting}
    end
  end

  defp compatible?(devices, name, required) do
    case Map.fetch(devices, name) do
      :error -> true
      {:ok, device} when is_map(device) -> Map.take(device, Map.keys(required)) == required
      _ -> false
    end
  end

  # Converge by observing the exact resource, never repeating a write the
  # server may have applied. Only a rejected ETag above permits another write.
  defp observe_write(client, {:ok, %Response{type: "async"} = response}, observe) do
    with {:ok, operation} <- Operation.from_response(client, response) do
      Operation.wait(operation, timeout: 60_000)
    end

    observe.()
  end

  defp observe_write(_client, _result, observe), do: observe.()
end
