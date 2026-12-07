defmodule MacusWeb.DockerEngine do
  @moduledoc """
  The owner route for the Docker engine (design decision 3 of
  `add-docker-engine`), with the runtime API's bearer credentials:

  | Route | Scope | Does |
  | --- | --- | --- |
  | `POST /docker/engine` | `runtime.write` | ensures the engine (`Macus.Docker.Engine.ensure/2`) |
  | `GET /docker/engine` | `runtime.read` | reports the engine record and its readiness |

  `docker setup` and `macus start` with Docker enabled call the first. It
  answers 200 with `project`, `instance`, `minimum`, `maximum` and
  `outdated`, or a JSON error: 503 `unavailable` (no measured engine image,
  or Docker not served because the gateway is on `ssl`), 503
  `runtime_not_ready`, or 502 for an engine failure. Nothing is retried.
  """

  @behaviour Plug

  import Plug.Conn

  alias Macus.Docker.{Engine, EngineCatalog, Readiness, State}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    conn = put_resp_content_type(conn, "application/json")

    with {:ok, scope} <- route(conn.method, conn.path_info),
         {:ok, owner} <- authenticate(conn, scope) do
      try do
        handle(conn, owner)
      after
        Macus.Auth.Streams.unregister()
      end
    else
      {:error, status, code, message} -> error(conn, status, code, message)
    end
  end

  defp route("POST", ["engine"]), do: {:ok, "runtime.write"}
  defp route("GET", ["engine"]), do: {:ok, "runtime.read"}
  defp route(_method, ["engine"]), do: {:error, 405, "method_not_allowed", "Use GET or POST."}
  defp route(_method, _path), do: {:error, 404, "not_found", "No Docker route has this path."}

  defp authenticate(conn, scope) do
    with {:ok, token} <- Macus.Auth.bearer_token(conn),
         {:ok, %{scopes: scopes} = verified} when is_list(scopes) <-
           Macus.Auth.Bearer.verify(token),
         {:ok, state, uid} <- Macus.Auth.owner(),
         true <- verified.owner_key == Macus.Auth.owner_key(uid) do
      cond do
        scope not in scopes ->
          {:error, 403, "forbidden", "The credential lacks the #{scope} scope."}

        Macus.Auth.Streams.register(verified.credential, verified.expires_at) != :ok ->
          {:error, 503, "unavailable", "The request cannot be tracked for revocation."}

        true ->
          {:ok, %{state: state, uid: uid}}
      end
    else
      _ -> {:error, 401, "unauthorized", "A valid Macus bearer credential is required."}
    end
  end

  defp handle(%{method: "POST"} = conn, _owner) do
    if Macus.Docker.serving?() do
      case Engine.ensure() do
        {:ok, status} ->
          send_resp(conn, 200, Jason.encode!(status))

        {:error, :unavailable} ->
          error(
            conn,
            503,
            "unavailable",
            "No measured Docker engine image is pinned in this release."
          )

        {:error, :runtime_not_ready} ->
          error(conn, 503, "runtime_not_ready", "The runtime is not ready; run macus start.")

        {:error, reason} when reason in [:native_engine_not_ready, :native_shim_unavailable] ->
          error(conn, 503, Atom.to_string(reason), Macus.Docker.describe(reason))

        {:error, :uncertain} ->
          error(
            conn,
            503,
            "uncertain",
            "Incus did not confirm the last change; run the setup again to reconcile it."
          )

        {:error, reason} ->
          error(conn, 502, "engine_failed", "The engine could not be ensured: #{inspect(reason)}")
      end
    else
      not_served(conn)
    end
  catch
    :exit, _ -> error(conn, 503, "unavailable", "Docker is unavailable on this server.")
  end

  defp handle(%{method: "GET"} = conn, owner) do
    if Macus.Docker.serving?() do
      record =
        case State.load(owner.state, owner.uid) do
          {:ok, nil} ->
            %{"enabled" => false}

          {:ok, record} ->
            record
            |> Map.take([:enabled, :project, :instance, :catalog_id, :fingerprint])
            |> Map.new(fn {key, value} -> {to_string(key), value} end)

          {:error, reason} ->
            %{"error" => to_string(reason)}
        end

      engine =
        case Readiness.check() do
          {:ok, snapshot} ->
            %{
              "state" => "ready",
              "minimum" => snapshot.capabilities.minimum,
              "maximum" => snapshot.capabilities.maximum
            }

          {:error, state} ->
            %{"state" => to_string(state), "message" => Macus.Docker.describe(state)}
        end

      engine =
        with %{"fingerprint" => fingerprint} when is_binary(fingerprint) <- record,
             {:ok, catalog} <- EngineCatalog.current() do
          Map.put(engine, "outdated", fingerprint != catalog.fingerprint)
        else
          _ -> engine
        end

      send_resp(conn, 200, Jason.encode!(%{"docker" => record, "engine" => engine}))
    else
      not_served(conn)
    end
  end

  defp not_served(conn),
    do:
      error(
        conn,
        503,
        "unavailable",
        "Docker is served only when the gateway transport is teals (server/gateway.json)."
      )

  defp error(conn, status, code, message) do
    send_resp(conn, status, Jason.encode!(%{"error" => code, "message" => message}))
  end
end
