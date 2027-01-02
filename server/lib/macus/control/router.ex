defmodule Macus.Control.Router do
  @moduledoc """
  The `/control` routes of the owner's control socket (`Macus.Control`).
  Every request acts as the owner actor; the peer UID check already ran.

  Bodies and responses are JSON. Responses never carry a secret except a
  newly issued token, once, in the issuing response (`"token"`). Errors are
  `{"error": {"code": "...", "message": "..."}}` with a status that names
  the kind: 400 invalid request, 404 not found, 409 conflict, 503 store
  unavailable.

      GET  /control/tokens                   bearer tokens
      POST /control/tokens                   issue {principal, scopes, expires_at?}
      POST /control/tokens/local             prepare the local CLI token {current}
      POST /control/tokens/:id/revoke        revoke
      GET  /control/trust-tokens             enrollment tokens
      POST /control/trust-tokens             issue {name, addresses, server_fingerprint,
                                                    expires_at, client_fingerprint?, scope?}
      POST /control/trust-tokens/:id/revoke  revoke
      GET  /control/agent-clients            active agent clients, and the path of
                                             agents to instances
      POST /control/agent-clients            issue {name, allow_changes, expires_at?}
      POST /control/agent-clients/:name/complete
                                             retire the client's other tokens {token_id}
      POST /control/agent-clients/:name/remove
                                             revoke and remove {token_id?}
      GET  /control/agent-projects           the projects agents may use through exOS,
                                             and which of them Macus made
      POST /control/agent-projects           name those of the owner {projects} and close
                                             the owner's others; after a switch it only
                                             closes. Says what agents lack in them
      GET  /control/agent-projects/:name     the project of this name that is open or that
                                             Macus still opens
      POST /control/agent-projects/:number/close
                                             close this one {revision}, or cancel its
                                             opening
      GET  /control/agent-images             the images agents may use, whether the image
                                             server has newer versions, and the removed
                                             ones that exOS can still allow
      POST /control/agent-images/plan        what the owner would allow {add: NAME} or
                                             {update: NAME | null}; changes nothing
      POST /control/agent-images             allow exactly that {plan, confirm}
      POST /control/agent-images/remove      take one away {name}, and whether exOS has
                                             confirmed it
      GET  /control/exos-incus-access        what exOS can use in Incus, for the owner
      GET  /control/exos-baseline            whether exOS uses the list of projects, images
                                             and limits, and what the owner can do
      POST /control/exos-incus-certificate/replace
                                             replace its certificate {confirm}
      GET  /control/agent-route              the path of agents to instances, and what a
                                             switch to exOS still needs
      POST /control/agent-route              change it {route: "exos" | "direct", confirm}
      GET  /control/agent-grants             what exOS has, or has to confirm, for each agent
      GET  /control/exos                     this installation's exOS host ID, its reader
                                             keys and what is wrong with them, and what
                                             stays in the baseline because entries of the
                                             owner still name it
      POST /control/exos/reader-key          make the next reader key {confirm,
                                             lose_sealed_content}
      GET  /control/docker                   the Docker engine record, or null
      GET  /control/events?record=KIND&id=ID a record's events, oldest first

  `KIND` is `bearer_token`, `trust_token`, `agent_client` (the ID of its
  token), `agent_grant`, `docker_engine` (ID `engine`) or `setup_run`.
  """

  use Plug.Router

  import Ecto.Query

  alias Macus.Access.{Agents, Closing, Grant, Grants, Images, Members, Project, Projects}
  alias Macus.Access.Images.Catalog
  alias Macus.Auth.Token
  alias Macus.Docker.State
  alias Macus.ExOS.{Baseline, Identity, OwnerGrantsDelivery, Switch}
  alias Macus.{Incus, Repo, Store}

  alias Macus.Store.{
    BearerToken,
    BearerTokens,
    DockerEngine,
    Event,
    ExOSBaselines,
    RouteGate,
    SetupRun,
    TrustToken,
    TrustTokens,
    WorkloadRoutes
  }

  # How long a command waits for exOS after an image is allowed. The rest goes on alone.
  @settle_ms 20_000

  plug :match

  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    length: 65_536

  plug :dispatch

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, %{store: store} = opts) do
    conn |> put_private(:macus_store, store) |> super(opts)
  rescue
    error in Plug.Parsers.ParseError ->
      _ = error
      reply(conn, 400, error("invalid_request", "The request body is not JSON"))
  end

  get "/control/tokens" do
    run(conn, fn _store ->
      {:ok, 200, %{"tokens" => Enum.map(BearerTokens.list(), &BearerTokens.to_map/1)}}
    end)
  end

  post "/control/tokens" do
    params = conn.body_params

    run(conn, fn store ->
      with {:ok, expires_at} <- optional_time(params["expires_at"]),
           {:ok, token, record} <-
             BearerTokens.issue(store.uid, params["principal"], params["scopes"],
               expires_at: expires_at
             ) do
        {:ok, 201, %{"token" => token, "record" => BearerTokens.to_map(record)}}
      end
    end)
  end

  post "/control/tokens/local" do
    current =
      with token when is_binary(token) <- conn.body_params["current"],
           {:ok, id, secret} <- Token.parse(token) do
        %{"id" => id, "verifier" => Token.verifier(secret)}
      else
        _ -> nil
      end

    run(conn, fn store ->
      case BearerTokens.prepare_local(store.uid, current) do
        {:ok, :kept} ->
          {:ok, 200, %{"issued" => false}}

        {:ok, {:issued, token, record}} ->
          {:ok, 201,
           %{"issued" => true, "token" => token, "record" => BearerTokens.to_map(record)}}

        {:error, reason} ->
          {:error, reason}
      end
    end)
  end

  post "/control/tokens/:id/revoke" do
    run(conn, fn store ->
      with {:ok, record, already} <- BearerTokens.revoke(store.uid, id) do
        {:ok, 200, %{"record" => BearerTokens.to_map(record), "already_revoked" => already}}
      end
    end)
  end

  get "/control/trust-tokens" do
    run(conn, fn _store ->
      {:ok, 200, %{"tokens" => Enum.map(TrustTokens.list(), &TrustTokens.to_map/1)}}
    end)
  end

  post "/control/trust-tokens" do
    params = conn.body_params

    run(conn, fn store ->
      with {:ok, token, record} <- TrustTokens.issue(store.uid, params) do
        {:ok, 201, %{"token" => token, "record" => TrustTokens.to_map(record)}}
      end
    end)
  end

  post "/control/trust-tokens/:id/revoke" do
    run(conn, fn store ->
      with {:ok, record, already} <- TrustTokens.revoke(store.uid, id) do
        {:ok, 200, %{"record" => TrustTokens.to_map(record), "already_revoked" => already}}
      end
    end)
  end

  get "/control/agent-clients" do
    run(conn, fn store ->
      {route, clients} = Agents.listing(fn -> view(store) end)

      {:ok, 200,
       %{
         "clients" => local_access(clients, store),
         "closing" => Closing.waiting(store.state, store.uid),
         "workload_route" => route
       }}
    end)
  end

  post "/control/agent-clients" do
    params = conn.body_params

    run(conn, fn store ->
      with {:ok, expires_at} <- optional_time(params["expires_at"]),
           {:ok, token, client} <-
             OwnerGrantsDelivery.add(
               store.state,
               store.uid,
               params["name"],
               params["allow_changes"],
               expires_at: expires_at
             ) do
        [shown] = shown([client], store)
        {:ok, 201, %{"token" => token, "client" => shown}}
      end
    end)
  end

  post "/control/agent-clients/:name/complete" do
    run(conn, fn store ->
      with {:ok, client, replaced} <-
             Agents.complete(store.uid, name, conn.body_params["token_id"]) do
        # The end of the earlier token can end access that the new one lacks.
        :ok = OwnerGrantsDelivery.settle(store.state)
        [shown] = shown([client], store)

        {:ok, 200,
         %{
           "client" => shown,
           "replaced" => Enum.map(replaced, &Agents.to_map/1)
         }}
      end
    end)
  end

  post "/control/agent-clients/:name/remove" do
    run(conn, fn store ->
      with {:ok, removed} <- Agents.remove(store.uid, name, conn.body_params["token_id"]) do
        {:ok, 200, %{"removed" => Enum.map(removed, &Agents.to_map/1)}}
      end
    end)
  end

  get "/control/agent-projects" do
    run(conn, fn store ->
      {projects, closing} = Closing.show(store.state, store.uid)

      {:ok, 200,
       %{"projects" => projects, "made_by_macus" => made(projects), "closing" => closing}}
    end)
  end

  post "/control/agent-projects" do
    run(conn, fn store ->
      names = conn.body_params["projects"]

      with {:ok, change} <- Closing.change(store.state, store.uid, names) do
        {:ok, 200,
         %{
           "projects" => change.projects,
           "made_by_macus" => made(change.projects),
           "closed" => change.closed,
           "closing" => change.closing,
           "checks" => Incus.Profile.check(store.state, store.uid, names)
         }}
      end
    end)
  end

  # Of both kinds. The number and the revision say which one the owner saw.
  get "/control/agent-projects/:name" do
    run(conn, fn _store ->
      with %Project{} = project <- Projects.named(name) || {:error, :not_found} do
        {:ok, 200,
         %{
           "project" => %{
             "number" => project.id,
             "revision" => project.revision,
             "name" => name,
             "state" => project.current_state,
             "made_by_macus" => project.address != nil,
             "agents" => for("agent:" <> agent <- Members.holders(project), do: agent)
           }
         }}
      end
    end)
  end

  post "/control/agent-projects/:number/close" do
    run(conn, fn store ->
      with {number, ""} <- Integer.parse(number),
           revision when is_integer(revision) <- conn.body_params["revision"],
           {:ok, done} <- Closing.close(store.state, store.uid, {number, revision}) do
        {:ok, 200,
         %{
           "project" => done.project,
           "cancelled" => done.cancelled,
           "closing" => done.closing,
           "workload_route" => done.route
         }}
      else
        {:error, _reason} = error -> error
        _ -> {:error, :invalid_project}
      end
    end)
  end

  get "/control/agent-images" do
    # An image server that does not answer must not cost the owner the list.
    :ok = MacusWeb.IdleTimeout.cover(conn, Catalog.longest())

    run(conn, fn store ->
      with {:ok, entries} <- Incus.Images.show(store.state),
           {:ok, newer, problem} <- on_server(store.state) do
        images =
          for entry <- entries,
              do: Map.put(image(entry), "newer", newer(newer, entry.name, problem))

        {:ok, 200,
         %{
           "images" => images,
           "removing" => Images.leaving() -- Enum.map(entries, & &1.name),
           "image_server_problem" => problem
         }}
      end
    end)
  end

  post "/control/agent-images/plan" do
    :ok = MacusWeb.IdleTimeout.cover(conn, Incus.Images.longest())

    run(conn, fn store ->
      request =
        case conn.body_params do
          %{"add" => name} -> {:add, name}
          %{"update" => name} -> {:update, name}
          _ -> {:add, nil}
        end

      with {:ok, plan} <- Incus.Images.plan(store.state, request) do
        images =
          for %{name: name, version: version, before: before} <- plan.images,
              do:
                version
                |> version()
                |> Map.merge(%{
                  "name" => name,
                  "size" => version.size,
                  "replaces" => before && DateTime.to_iso8601(before)
                })

        {:ok, 200,
         %{
           "plan" => plan.id,
           "route" => WorkloadRoutes.current(),
           "images" => images,
           "names" => plan.names,
           "agents" => for("agent:" <> name <- plan.agents, do: name),
           "gone" => plan.left
         }}
      end
    end)
  end

  post "/control/agent-images" do
    :ok = MacusWeb.IdleTimeout.cover(conn, Incus.Images.longest() + @settle_ms)

    run(conn, fn store ->
      with %{"confirm" => true, "plan" => id} when is_binary(id) <- conn.body_params,
           {:ok, entries} <- Incus.Images.confirm(store.state, id, @settle_ms) do
        {:ok, 200, %{"images" => Enum.map(entries, &image/1)}}
      else
        {:error, reason} -> {:error, reason}
        _ -> {:error, :images_not_confirmed}
      end
    end)
  end

  post "/control/agent-images/remove" do
    run(conn, fn store ->
      with {:ok, removed} <- Incus.Images.remove(store.state, store.uid, conn.body_params["name"]) do
        {:ok, 200,
         %{
           "removed" => removed.name,
           "route" => WorkloadRoutes.current(),
           "confirmed_by_exos" => removed.confirmed,
           "same_version" => removed.same
         }}
      end
    end)
  end

  get "/control/exos-incus-access" do
    run(conn, fn store -> {:ok, 200, %{"access" => Incus.Access.show(store.state)}} end)
  end

  get "/control/exos-baseline" do
    run(conn, fn store ->
      {:ok, 200, %{"baseline" => Baseline.Status.show(store.state, store.uid)}}
    end)
  end

  post "/control/exos-incus-certificate/replace" do
    :ok = MacusWeb.IdleTimeout.cover(conn, Incus.Access.longest())

    run(conn, fn store ->
      confirmed = conn.body_params["confirm"] == true

      with {:ok, done} <- Incus.Access.replace(store.state, store.uid, confirmed) do
        {:ok, 200, %{"replaced" => done.replaced, "runtime_off" => done.off}}
      end
    end)
  end

  get "/control/agent-route" do
    run(conn, fn store ->
      with {:ok, status} <- Switch.status(store.state) do
        missing =
          for code <- status.missing, do: %{"code" => code, "message" => Switch.describe(code)}

        {:ok, 200,
         %{
           "route" => status.route,
           "changes" => status.count,
           "changing_to" => status.changing,
           "missing" => missing
         }}
      end
    end)
  end

  post "/control/agent-route" do
    # Running requests may take that long to end.
    :ok = MacusWeb.IdleTimeout.cover(conn, RouteGate.longest())

    run(conn, fn store ->
      %{"route" => route} = params = Map.merge(%{"route" => nil}, conn.body_params)
      confirmed = params["confirm"] == true

      with {:ok, change} <- Switch.change(store.state, store.uid, route, confirmed) do
        {:ok, 200,
         %{
           "route" => change.route,
           "changed" => change.changed,
           "cancelled" => change.cancelled,
           "ended" => change.ended
         }}
      end
    end)
  end

  get "/control/agent-grants" do
    run(conn, fn _store ->
      {:ok, 200, %{"grants" => Enum.map(Grants.open(), &Grants.to_map/1)}}
    end)
  end

  get "/control/exos" do
    run(conn, fn store ->
      status = Identity.status(store.state, store.uid)

      problem =
        with {code, message} <- status.problem && Identity.describe(status.problem),
             do: %{"code" => code, "message" => message}

      {:ok, 200,
       %{
         "host_id" => status.host_id,
         "reader_key" => status.reader_key,
         "next_reader_key" => status.next_reader_key,
         "problem" => problem,
         "baseline_waiting" =>
           for(
             %{kind: kind, value: value, entries: entries} <- ExOSBaselines.waiting(),
             do: %{"kind" => kind, "value" => value, "entries" => entries}
           )
       }}
    end)
  end

  post "/control/exos/reader-key" do
    run(conn, fn store ->
      opts = [
        confirmed: conn.body_params["confirm"] == true,
        lose: conn.body_params["lose_sealed_content"] == true
      ]

      with {:ok, id} <- Identity.replace(store.state, store.uid, opts),
           do: {:ok, 200, %{"next_reader_key" => id}}
    end)
  end

  get "/control/docker" do
    run(conn, fn _store ->
      engine =
        case State.engine() do
          nil ->
            nil

          %DockerEngine{} = engine ->
            engine
            |> State.to_record()
            |> Map.new(fn
              {:compose_placements, placements} ->
                {"compose_placements", Map.new(placements, fn {k, v} -> {k, to_string(v)} end)}

              {key, value} ->
                {to_string(key), value}
            end)
            |> Map.put("state", engine.current_state)
        end

      {:ok, 200, %{"engine" => engine}}
    end)
  end

  get "/control/events" do
    conn = fetch_query_params(conn)

    run(conn, fn _store ->
      with {:ok, record} <- record(conn.query_params["record"], conn.query_params["id"]) do
        events =
          from(e in Event.of(record), order_by: e.id, preload: :actor)
          |> Repo.all()
          |> Enum.map(&event/1)

        {:ok, 200, %{"events" => events}}
      end
    end)
  end

  match _ do
    reply(conn, 404, error("not_found", "No control route #{conn.method} #{conn.request_path}"))
  end

  defp record(kind, id) when is_binary(id) do
    case kind do
      "bearer_token" -> find(BearerToken, :token_id, id)
      "trust_token" -> find(TrustToken, :token_id, id)
      "agent_client" -> agent_client(id)
      "agent_grant" -> agent_grant(id)
      "docker_engine" -> find(DockerEngine, :key, id)
      "setup_run" -> find(SetupRun, :run_id, id)
      _ -> {:error, :invalid_record}
    end
  end

  defp record(_kind, _id), do: {:error, :invalid_record}

  defp agent_client(token_id) do
    with %BearerToken{id: token} <- BearerTokens.get(token_id) || {:error, :not_found},
         do: find(Macus.Access.Agent, :bearer_token_id, token)
  end

  defp agent_grant(id) do
    case Integer.parse(id) do
      {number, ""} -> find(Grant, :id, number)
      _ -> {:error, :not_found}
    end
  end

  defp find(schema, field, id) do
    case Repo.get_by(schema, [{field, id}]) do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  defp event(event) do
    %{
      "name" => event.name,
      "domain" => event.domain,
      "actor" => event.actor.key,
      "at" => DateTime.to_iso8601(event.inserted_at),
      "changes" => event.metadata.changes,
      "comment" => event.metadata.comment,
      "parameters" => event.metadata.parameters
    }
  end

  defp optional_time(nil), do: {:ok, nil}

  defp optional_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, :invalid_expiry}
    end
  end

  defp optional_time(_value), do: {:error, :invalid_expiry}

  defp run(conn, fun) do
    store = conn.private.macus_store

    result =
      case Store.run(store.state, fn -> fun.(store) end) do
        {:error, :store_unavailable} -> {:error, :store_unavailable}
        other -> other
      end

    # What it changed can end an agent's access, which exOS then has to know.
    if conn.method == "POST", do: OwnerGrantsDelivery.kick(store.state)

    case result do
      {:ok, status, body} -> reply(conn, status, body)
      {:error, reason} -> failure(conn, reason)
    end
  end

  defp failure(conn, reason) do
    {status, code, message} = describe(reason)
    reply(conn, status, error(code, message))
  end

  defp made(projects) do
    given = Projects.given()
    Enum.filter(projects, &(given[&1] != nil))
  end

  defp image(entry) do
    Map.merge(version(entry), %{
      "name" => entry.name,
      "agents" => entry.agents,
      "waiting_for" => entry.waiting && Atom.to_string(entry.waiting),
      "projects" => entry.projects
    })
  end

  defp version(%{fingerprint: fingerprint, released_at: at}),
    do: %{"fingerprint" => fingerprint, "released_at" => DateTime.to_iso8601(at)}

  # Without the image server the rest of the list is still right.
  defp on_server(state) do
    case Incus.Images.newer(state) do
      {:ok, newer} -> {:ok, newer, nil}
      {:error, {:catalog, _} = reason} -> {:ok, %{}, elem(describe(reason), 2)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp newer(newer, name, nil) do
    case newer[name] do
      nil -> %{"state" => "none"}
      :gone -> %{"state" => "gone"}
      version -> Map.put(version(version), "state", "available")
    end
  end

  defp newer(_newer, _name, _problem), do: %{"state" => "unknown"}

  defp shown(clients, store) do
    clients |> Agents.shown(fn -> view(store) end) |> local_access(store)
  end

  defp view(store), do: Incus.Access.limit(OwnerGrantsDelivery.view(), store.state)

  defp local_access(clients, store) do
    Agents.local_access(clients, fn -> Identity.readable(store.state, store.uid) end)
  end

  @doc false
  def describe(:store_unavailable),
    do: {503, "store_unavailable", "The server store (server/macus.db) is unavailable"}

  def describe(:not_found), do: {404, "not_found", "No such record"}

  def describe(:invalid_principal),
    do:
      {400, "invalid_request",
       "A principal is 1-128 characters: letters, digits, '.', '_', '@' or '-', starting with a letter or digit"}

  def describe(:reserved_principal),
    do:
      {400, "invalid_request",
       "#{BearerTokens.local_principal()} is reserved for the credential macus start prepares; choose another principal"}

  def describe(:invalid_scopes),
    do:
      {400, "invalid_request",
       "Scopes must be distinct and from: #{Enum.join(Token.scopes(), ", ")}"}

  def describe(:invalid_expiry),
    do: {400, "invalid_request", "The expiry is not a valid future time in range"}

  def describe(:invalid_name),
    do:
      {400, "invalid_request",
       "A name is 1-128 characters: letters, digits, '.', '_', '@' or '-', starting with a letter or digit"}

  def describe(:invalid_client_name),
    do:
      {400, "invalid_request",
       "A client name is 1-63 characters: lowercase letters, digits, '_' or '-', starting with a letter or digit"}

  def describe(:invalid_access),
    do: {400, "invalid_request", "allow_changes is true or false"}

  def describe(:token_expired),
    do: {409, "conflict", "The new token has already expired"}

  def describe(:invalid_addresses),
    do: {400, "invalid_request", "Give 1 to 8 distinct HOST:PORT addresses"}

  def describe(:invalid_fingerprint),
    do: {400, "invalid_request", "Certificate fingerprints are lowercase SHA-256 hex"}

  def describe(:invalid_scope),
    do: {400, "invalid_request", "A trust token scope is incus or docker"}

  def describe(:unbound_docker_token),
    do: {400, "invalid_request", "A docker trust token must be bound to a client certificate"}

  def describe(:invalid_record),
    do:
      {400, "invalid_request",
       "record is bearer_token, trust_token, agent_client, agent_grant, docker_engine or setup_run, with an id"}

  def describe(:invalid_projects),
    do:
      {400, "invalid_request",
       "Give at most 64 distinct project names: letters, digits, '_', '.' or '-', not starting with '.' or '-'"}

  def describe(:projects_in_use),
    do:
      {409, "conflict",
       "Agents use exOS already, so you can close their projects but not open another one. Nothing was changed"}

  def describe(:name_taken),
    do:
      {409, "conflict",
       "Macus made a project of one of these names for a repository or a folder, and this command changes only projects that you made yourself. To close one that Macus made, run macus mcp project close PROJECT. Nothing was changed"}

  def describe(:invalid_project),
    do: {400, "invalid_request", "Give the number and the revision of the project"}

  def describe(:changed),
    do:
      {409, "conflict",
       "The project was changed or closed since you looked at it. Nothing was changed now. Look at it again"}

  def describe(:too_many_projects),
    do:
      {409, "conflict",
       "At most 64 projects can be open to agents. Close one first. Nothing was changed"}

  def describe(:no_incus_connection),
    do:
      {409, "conflict",
       "This Macus does not let exOS use Incus yet, so there is no certificate to replace. Nothing was changed"}

  def describe(:no_incus_program),
    do:
      {409, "conflict",
       "This appliance does not let exOS use Incus, so there is no certificate to replace. Nothing was changed. Run macus runtime upgrade"}

  def describe(problem) when problem in [:other_host, :host_unverified] do
    %{"message" => message} = Incus.Access.host_problem(problem)
    {409, "conflict", message <> " No certificate was requested"}
  end

  def describe(:certificate_not_confirmed),
    do: {400, "invalid_request", "The replacement was not confirmed. Nothing was changed"}

  def describe(:invalid_image),
    do:
      {400, "invalid_request",
       "An image is named as on #{Catalog.host()}, such as debian/13. Nothing was changed"}

  def describe(:unknown_image),
    do: {404, "not_found", "Your agents have no image of this name. Nothing was changed"}

  def describe(:no_images),
    do: {409, "conflict", "You have not allowed any image for agents yet. Nothing was changed"}

  def describe(:too_many_images),
    do:
      {409, "conflict",
       "At most #{Images.most()} images can be allowed. Remove one first. Nothing was changed"}

  def describe(:images_not_confirmed),
    do: {400, "invalid_request", "The images were not confirmed. Nothing was changed"}

  def describe(:plan_gone),
    do:
      {409, "conflict",
       "It took too long to confirm, or the Macus server started again. Nothing was changed. Run the command again"}

  def describe(:images_changed),
    do:
      {409, "conflict",
       "The images or the agents changed meanwhile, so this is not what you were asked. No agent can use the new versions. Run the command again"}

  def describe(:images_not_running),
    do:
      {503, "images_unavailable",
       "The Macus server is still starting. Nothing was changed; retry"}

  def describe(:images_busy),
    do:
      {409, "conflict",
       "Another command about images is still running. Nothing was changed; retry later"}

  def describe(:images_unknown),
    do:
      {503, "images_unavailable",
       "It is not known whether your agents have the new versions. Look at the images before you try again"}

  def describe({:catalog, {:no_image, name}}),
    do: {404, "not_found", "#{Catalog.host()} has no image #{name}. Nothing was changed"}

  def describe({:catalog, {:no_container, name}}),
    do:
      {409, "conflict",
       "#{Catalog.host()} has #{name}, but not as a container for ARM64, so it cannot run on this Mac. Nothing was changed"}

  def describe({:catalog, reason}) do
    problem =
      case reason do
        :unreachable -> "does not answer"
        :untrusted -> "has no valid certificate"
        :redirected -> "wants to send Macus to another address, which it does not follow"
        :too_large -> "sent more than Macus reads"
        :too_slow -> "took too long"
        :no_catalog -> "gave an answer that is no list of images"
      end

    {503, "image_server", "#{Catalog.host()} #{problem}. Nothing was changed"}
  end

  def describe({:incus, :unavailable}),
    do: {503, "incus_unavailable", "Incus does not answer. Nothing was changed"}

  def describe({:incus, {project, :missing}}),
    do:
      {409, "conflict",
       "Incus has no project #{project}, which is open to agents. Nothing was changed"}

  def describe({:incus, {project, :server_refused}}),
    do:
      {409, "conflict",
       "The project #{project} does not allow images from #{Catalog.host()}, and Macus keeps the images there. Add that server to its setting restricted.images.servers, or remove the setting. Nothing was changed"}

  def describe({:incus, {project, :creates_refused}}),
    do:
      {409, "conflict",
       "Agents cannot create containers in the project #{project}. It has the setting restricted.images.servers, and then Incus refuses each container from an image that is already there, whatever the setting says. Remove it with incus project unset macus:#{project} restricted.images.servers, or close the project to agents. Nothing was changed"}

  def describe({:incus, {project, _reason}}),
    do:
      {503, "incus_unavailable",
       "Incus did not say what is in the project #{project}. Nothing was changed"}

  def describe({:alias_taken, project, name}),
    do:
      {409, "conflict",
       "The project #{project} has an alias #{name} that Macus did not make, and Macus never moves it. Delete or rename it. Nothing was changed"}

  def describe({:not_copied, name, project, _reason}),
    do:
      {503, "incus_unavailable",
       "Incus did not get #{name} for the project #{project}. The image server may not have this version any more, or the disk is full. Agents keep the versions that they had, and Macus deletes what it copied"}

  def describe(:invalid_route), do: {400, "invalid_request", "route is exos or direct"}

  def describe({:switch_refused, missing}) do
    reasons = Enum.map_join(missing, " ", &Switch.describe/1)
    {409, "conflict", "Agents cannot use exOS yet, and nothing was changed. #{reasons}"}
  end

  def describe(:no_reader_key),
    do: {409, "conflict", "exOS is not set up on this Macus yet, so there is no key to replace"}

  def describe(:replacement_not_confirmed),
    do:
      {400, "invalid_request",
       "exOS restarts with the new key. Requests that wait for your approval end, and agents have to ask again. What is recorded already stays readable. It was not confirmed, so nothing was changed"}

  def describe({:sealed_content, reason}) do
    {_code, message} = Identity.describe({:reader_key, reason})

    {409, "conflict",
     "#{message} If you have the file in a backup of this Mac, bring it back instead. A new key opens nothing that was sealed to the old one. Nothing was changed"}
  end

  def describe({kind, _reason} = problem) when kind in [:reader_key, :signing_key] do
    {_code, message} = Identity.describe(problem)
    {409, "conflict", message <> " Nothing was changed"}
  end

  def describe(:route_not_confirmed),
    do:
      {400, "invalid_request",
       "This changes how every agent reaches instances, and it was not confirmed. Nothing was changed"}

  def describe(:switch_cancelled),
    do: {409, "conflict", "The switch to exOS was cancelled. Agents stay on the direct path"}

  def describe(:route_changing),
    do: {409, "conflict", "Another command is changing how agents reach instances; retry"}

  def describe(:route_change_unknown),
    do:
      {503, "store_unavailable",
       "It is not known whether agents changed to the other path. Look at it before you try again"}

  def describe(:agreement_needed),
    do:
      {409, "conflict", "exOS has not allowed changes for this agent. Nothing was issued; retry"}

  def describe({:agreement, {:refused, code}}),
    do:
      {409, "conflict",
       "exOS refused to allow changes for this agent (#{code}). No token was issued, and the agent keeps the access it had"}

  def describe({:agreement, {:not_sent, "policy_too_large"}}),
    do:
      {409, "conflict",
       "Macus could not add the proposed grants because they exceed the exOS limit of 262,144 bytes. No token was issued"}

  def describe({:agreement, {:not_sent, "policy_grant_limit"}}),
    do:
      {409, "conflict",
       "Macus could not add the proposed grants. exOS allows at most 256 grant entries. No token was issued"}

  def describe({:agreement, {:not_sent, "policy_selector_limit"}}),
    do:
      {409, "conflict",
       "Macus could not add this agent's grants. exOS allows at most 256 approver entries and 256 operator reader entries. No token was issued"}

  def describe({:agreement, {:not_sent, "policy_baseline_pending"}}),
    do:
      {409, "conflict",
       "exOS does not use the newest list of what agents may do yet, so changes were not allowed for this agent. No token was issued, and the agent keeps the access it had. Try again in a few seconds"}

  def describe({:agreement, {:not_sent, _code}}),
    do:
      {503, "exos_unavailable",
       "exOS does not answer, so changes were not allowed for this agent. No token was issued, and the agent keeps the access it had"}

  def describe({:agreement, {:unknown, "withdrawal_outstanding"}}),
    do:
      {503, "exos_unavailable",
       "exOS has not confirmed yet that this agent's earlier access ended. No token was issued; retry in a minute"}

  # A token can have been issued just then. No one has its secret, and the next
  # one replaces it.
  def describe({:agreement, {:unknown, "timeout"}}),
    do:
      {503, "exos_unavailable",
       "Macus did not finish in time, and it is not known whether exOS allowed changes for this agent. Its token file still works as before; retry"}

  def describe({:agreement, {:unknown, _code}}),
    do:
      {503, "exos_unavailable",
       "exOS did not confirm the grants for this agent, and it is not known whether it has them. No token was issued, so the agent cannot use them, and Macus takes them back. Retry in a minute"}

  def describe(:too_many_tokens),
    do: {409, "conflict", "The store holds the most tokens it allows; revoke some first"}

  def describe({:not_issued, state}),
    do: {409, "conflict", "The token is #{state} and can no longer be revoked"}

  def describe(:state_changed),
    do: {409, "conflict", "The record changed concurrently; retry"}

  def describe(:invalid_transition),
    do: {409, "conflict", "The record's state does not allow that"}

  def describe(_reason), do: {500, "internal", "The control request failed"}

  defp error(code, message), do: %{"error" => %{"code" => code, "message" => message}}

  defp reply(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
