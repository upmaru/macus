defmodule Macus.Incus.Images do
  @moduledoc """
  Gets the images that the owner chose for agents into Incus, as design decision 6 of
  `deliver-exos-baseline` says. One process for each served state does it, so two
  commands never work at the same time.

  ## A command that allows more

  1. `plan/2` reads the catalog of the image server (`Macus.Access.Images.Catalog`) and
     says which exact versions the owner would get and for which agents. Nothing changes.
  2. The owner confirms this plan, and no other: `confirm/3` has its number.
  3. Incus gets each version into its project `default` and into each open agent project.
     If that fails anywhere, the versions are given up and nothing else has changed.
  4. Then they count in the store, and the next baseline lists them
     (`Macus.Store.ExOSBaselines`).
  5. `listed/2` says that exOS uses that baseline. Now the name of the image, its alias,
     moves to the new version in each project.
  6. The owner grants get the new versions (`Macus.ExOS.OwnerGrants`).
  7. What Macus copied itself, and no list names any more, is deleted.

  5 and 7 are one comparison of Incus with the store. It also gives the images to a
  project that was opened meanwhile. It runs whenever something of it changed, and every
  ten minutes, because somebody can have changed something in Incus.

  Only 1 and 3 make a connection to the image server, Macus in 1 and Incus in 3, and
  only a command of the owner starts them. After a stop, nothing that was being copied
  goes on.

  A project that Macus still opens is not one of these. `Macus.Access.Opening` gives it
  each image in the version that its name means (`Macus.Access.Images.allowed/0`), and
  once it is open the comparison adds what came since.

  ## Less

  `remove/4` records what the owner takes away and then waits a moment for exOS. The
  baseline and Incus follow by themselves.

  ## What is the owner's

  Before anything is changed, both 1 and 3 look for an alias of the same name that Macus
  did not make. Then the command stops. An image without Macus's mark is used but never
  deleted (`Macus.Incus.Image`).

  Nothing here is logged, because names of projects and images belong to the owner.
  """

  use GenServer

  alias Macus.Access.{Images, Members, Projects}
  alias Macus.Access.Images.Catalog
  alias Macus.{Configuration, Repo, Store}
  alias Macus.ExOS.{OwnerGrantsDelivery, SeedDelivery}
  alias Macus.Incus.Image
  alias Macus.Store.WorkloadRoutes

  import Ecto.Query, only: [from: 2]

  # For all images of one command together.
  @copy_ms 900_000
  # A project can need some requests more, before and after the copies.
  @margin_ms 120_000
  @plan_ms 600_000
  @again_ms 600_000
  # As `Macus.Access.Closing`.
  @confirm_ms 10_000
  @poll_ms 50

  @typedoc "What an owner asks for. Without a name, `update` is for all images."
  @type request :: {:add, String.t()} | {:update, String.t() | nil}

  @typedoc """
  What the owner has to confirm. `id` is nil if there is nothing to do. `images` are the
  new versions, `names` all images that `agents` can use afterwards because of it, and
  `left` those that the server has no version of any more.
  """
  @type plan :: %{
          id: String.t() | nil,
          images: [
            %{name: String.t(), version: Catalog.version(), before: DateTime.t() | nil}
          ],
          names: [String.t()],
          agents: [String.t()],
          left: [String.t()]
        }

  @typedoc """
  An allowed image. `waiting` says what is missing before agents can use this version:
  the `:baseline` of exOS, a project (`projects` has them), or the owner `:grants`.
  """
  @type entry :: %{
          name: String.t(),
          fingerprint: String.t(),
          released_at: DateTime.t(),
          agents: [String.t()],
          waiting: nil | :baseline | :projects | :grants,
          projects: [String.t()]
        }

  @type reason ::
          :images_not_running
          | :images_busy
          | :images_unknown
          | :invalid_image
          | :unknown_image
          | :no_images
          | :too_many_images
          | :plan_gone
          | :images_changed
          | {:catalog, Catalog.reason() | {:no_image | :no_container, String.t()}}
          | {:incus,
             :unavailable | {String.t(), Image.reason() | :creates_refused | :server_refused}}
          | {:alias_taken, String.t(), String.t()}
          | {:not_copied, String.t(), String.t(), Image.reason()}

  @doc "The process of a serving gateway."
  @spec child_specs(Macus.Gateway.t() | nil) :: [Supervisor.child_spec()]
  def child_specs(nil), do: []

  def child_specs(%Macus.Gateway{state: state, uid: uid}),
    do: [{__MODULE__, state: state, uid: uid}]

  @doc """
  Options: `:state`, `:uid`, and for tests `:client` (`{module, function, args}`),
  `:catalog`, the options of `Macus.Access.Images.Catalog.read/1`, and `:plan_ms`, how
  long a plan can be confirmed.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: name(Keyword.fetch!(opts, :state)))

  defp name(state), do: {:via, Registry, {Store.registry(), key(state)}}
  defp key(state), do: {__MODULE__, Configuration.gateway_dir(state)}

  @doc "The longest that `confirm/3` takes without `wait_ms`, in ms."
  @spec longest() :: pos_integer()
  def longest, do: @copy_ms + @margin_ms

  @doc "The versions that the owner would get. Connects to the image server."
  @spec plan(Configuration.t(), request()) :: {:ok, plan()} | {:error, reason()}
  def plan(state, request) do
    call(state, {:plan, request}, Catalog.longest() + @margin_ms, :images_busy)
  end

  @doc """
  Does what the plan with the number `id` says. It is confirmed for these versions and
  agents, and if anything of it changed, this is an error. Then it waits for `wait_ms` at
  most until agents can use the images. Returns them as `show/1` does.

  After an error nothing that agents may use has changed, except `:images_unknown`.
  """
  @spec confirm(Configuration.t(), String.t(), non_neg_integer()) ::
          {:ok, [entry()]} | {:error, reason()}
  def confirm(state, id, wait_ms) do
    with {:ok, names} <- call(state, {:confirm, id}, longest(), :images_unknown),
         do: {:ok, wait(state, names, now() + wait_ms)}
  end

  defp call(state, request, timeout, otherwise) do
    GenServer.call(name(state), request, timeout)
  catch
    :exit, {:noproc, _call} -> {:error, :images_not_running}
    :exit, _reason -> {:error, otherwise}
  end

  defp wait(state, names, limit) do
    {:ok, entries} = show(state)
    entries = Enum.filter(entries, &(&1.name in names))

    if Enum.any?(entries, & &1.waiting) and now() < limit do
      Process.sleep(500)
      wait(state, names, limit)
    else
      entries
    end
  end

  @doc """
  Takes the image `name` away from agents and waits up to `:wait_ms` (10 seconds) until
  the owner grants of exOS have no version any more that only this image needs.

    * `confirmed`: whether that is so. It is nil while agents do not use exOS, because
      they reach Incus directly and exOS decides nothing for them.
    * `same`: the allowed images with the same version. Agents can still use those.

  Runs in the caller's `Macus.Store.run/2`. `config :macus, Macus.Incus.Images,
  wait_ms: ...` changes the time.
  """
  @spec remove(Configuration.t(), non_neg_integer(), term(), keyword()) ::
          {:ok, %{name: String.t(), confirmed: boolean() | nil, same: [String.t()]}}
          | {:error, :no_owner_actor | :unknown_image}
  def remove(state, uid, name, opts \\ []) do
    env = Application.get_env(:macus, __MODULE__, [])
    wait_ms = opts[:wait_ms] || env[:wait_ms] || @confirm_ms

    with {:ok, name} <- Images.remove!(uid, name) do
      same = Images.same(name)
      deadline = now() + wait_ms
      SeedDelivery.kick(state)
      # Also after a document that it was sending already, which can have the image.
      OwnerGrantsDelivery.settle(state, wait_ms)
      left? = left?(name, deadline)
      confirmed = if WorkloadRoutes.current() == "exos", do: left?
      {:ok, %{name: name, confirmed: confirmed, same: same}}
    end
  end

  defp left?(name, deadline) do
    cond do
      name not in Images.leaving() ->
        true

      now() >= deadline ->
        false

      true ->
        Process.sleep(@poll_ms)
        left?(name, deadline)
    end
  end

  @doc "Says that exOS uses a baseline with the versions `fingerprints`."
  @spec listed(Configuration.t(), [String.t()]) :: :ok
  def listed(state, fingerprints), do: GenServer.cast(name(state), {:listed, fingerprints})

  @doc """
  The allowed images, sorted by name. Connects to nothing and does not wait for a
  command. Runs in the caller's `Macus.Store.run/2`.
  """
  @spec show(Configuration.t()) :: {:ok, [entry()]} | {:error, :images_not_running}
  def show(state) do
    with {:ok, seen} <- seen(state) do
      agents = Images.agents()
      in_grants = in_grants()
      # Opened since the last comparison.
      new = Projects.list() -- seen.places

      {:ok,
       for %{name: name, fingerprint: fingerprint} = image <- Images.current() do
         named = for {"agent:" <> agent, names} <- agents, name in names, do: agent
         lacking = Enum.sort(new ++ (seen.lacking[{name, fingerprint}] || []))
         using = Enum.any?(named, &(Members.projects("agent:" <> &1) != []))

         waiting =
           cond do
             fingerprint not in seen.listed -> :baseline
             lacking != [] -> :projects
             using and fingerprint not in in_grants -> :grants
             true -> nil
           end

         Map.merge(image, %{agents: Enum.sort(named), waiting: waiting, projects: lacking})
       end}
    end
  end

  defp in_grants do
    case WorkloadRoutes.current() == "exos" && Store.OwnerGrants.active() do
      %{names: names} -> Map.keys(names["images"] || %{})
      _ -> []
    end
  end

  @doc """
  By name, the version that the image server has now, if it is newer than the allowed
  one. Connects to the image server, but not without an image. Runs in the caller's
  `Macus.Store.run/2`.
  """
  @spec newer(Configuration.t()) ::
          {:ok, %{String.t() => Catalog.version() | nil | :gone}} | {:error, reason()}
  def newer(state) do
    with {:ok, seen} <- seen(state),
         [_ | _] = names <- Enum.map(Images.current(), & &1.name),
         {:ok, catalog} <- read(seen.catalog) do
      {:ok,
       Map.new(names, fn name ->
         version = catalog[name]

         {name,
          cond do
            version == nil -> :gone
            Images.newer?(name, version) -> version
            true -> nil
          end}
       end)}
    else
      [] -> {:ok, %{}}
      error -> error
    end
  end

  defp read(opts) do
    with {:error, reason} <- Catalog.read(opts), do: {:error, {:catalog, reason}}
  end

  # What the process publishes, so that nobody waits for it.
  defp seen(state) do
    # The registry can still have a process that has just ended.
    with [{pid, %{} = seen}] <- Registry.lookup(Store.registry(), key(state)),
         true <- Process.alive?(pid) do
      {:ok, seen}
    else
      _ -> {:error, :images_not_running}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The process.

  @impl true
  def init(opts) do
    state = %{
      state: Keyword.fetch!(opts, :state),
      uid: Keyword.fetch!(opts, :uid),
      client: Keyword.get(opts, :client, {Macus.Live, :incus_client, ["macus"]}),
      plans: %{},
      plan_ms: Keyword.get(opts, :plan_ms, @plan_ms),
      # The last comparison that found or made everything as it should be.
      done: nil,
      seen: %{catalog: Keyword.get(opts, :catalog, []), listed: [], places: [], lacking: %{}}
    }

    run(state, &Images.abandon!/0)
    {:ok, publish(state, %{})}
  end

  defp publish(state, seen) do
    seen = Map.merge(state.seen, seen)
    Registry.update_value(Store.registry(), key(state.state), fn _ -> seen end)
    %{state | seen: seen}
  end

  defp run(state, fun), do: Store.run(state.state, fun)

  @impl true
  def handle_call({:plan, request}, _from, state) do
    case run(state, fn -> planned(request, state) end) do
      {:ok, %{id: nil} = plan} ->
        {:reply, {:ok, plan}, state}

      {:ok, plan} ->
        plans = Map.reject(state.plans, fn {_id, {_plan, until}} -> until < now() end)
        kept = Map.put(plan, :current, run(state, &Images.current/0))
        plans = Map.put(plans, plan.id, {kept, now() + state.plan_ms})
        {:reply, {:ok, plan}, %{state | plans: plans}}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call({:confirm, id}, _from, state) do
    {plan, plans} = Map.pop(state.plans, id)
    state = %{state | plans: plans}

    case plan do
      {plan, until} ->
        if now() < until,
          do: {:reply, run(state, fn -> applied(plan, state) end), %{state | done: nil}},
          else: {:reply, {:error, :plan_gone}, state}

      nil ->
        {:reply, {:error, :plan_gone}, state}
    end
  end

  @impl true
  def handle_cast({:listed, fingerprints}, state) do
    compare = fn ->
      key = {fingerprints, Images.current(), places(), Images.gone()}

      case state.done do
        {^key, at} -> if now() - at < @again_ms, do: state, else: compared(key, state)
        _ -> compared(key, state)
      end
    end

    case run(state, compare) do
      {:error, :store_unavailable} -> {:noreply, state}
      state -> {:noreply, state}
    end
  end

  # Step 1.

  defp planned(request, state) do
    with {:ok, names} <- names(request),
         {:ok, catalog} <- read(state.seen.catalog),
         {:ok, found, left} <- found(names, catalog, request) do
      before = Map.new(Images.current(), &{&1.name, &1.released_at})

      images =
        for {name, version} <- found,
            not Map.has_key?(before, name) or Images.newer?(name, version),
            do: %{name: name, version: version, before: before[name]}

      agents = Images.agents()
      names = Enum.map(found, &elem(&1, 0))
      nothing? = images == [] and Enum.all?(agents, fn {_, has} -> names -- has == [] end)

      plan = %{
        id:
          unless(nothing?, do: Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)),
        images: images,
        names: names,
        agents: agents |> Map.keys() |> Enum.sort(),
        left: left
      }

      new = Enum.count(images, &(&1.before == nil))

      with true <- map_size(before) + new <= Images.most() || {:error, :too_many_images},
           {:ok, _client, _places} <- if(nothing?, do: {:ok, nil, []}, else: checked(plan, state)),
           do: {:ok, plan}
    end
  end

  defp names({:add, name}),
    do: if(Images.name?(name), do: {:ok, [name]}, else: {:error, :invalid_image})

  defp names({:update, name}) do
    allowed = Enum.map(Images.current(), & &1.name)

    cond do
      name != nil and name in allowed -> {:ok, [name]}
      name != nil -> {:error, :unknown_image}
      allowed == [] -> {:error, :no_images}
      true -> {:ok, allowed}
    end
  end

  # One image that is gone from the server does not keep the others from an update.
  defp found(names, catalog, request) do
    {there, missing} = Enum.split_with(names, &catalog[&1])

    case {request, missing} do
      {{:update, nil}, _} ->
        {:ok, Enum.map(there, &{&1, catalog[&1]}), missing}

      {_, []} ->
        {:ok, Enum.map(there, &{&1, catalog[&1]}), []}

      {_, [name]} ->
        {:error,
         {:catalog, {if(Map.has_key?(catalog, name), do: :no_container, else: :no_image), name}}}
    end
  end

  # Whether each project can get and use the images, before anything changes.
  defp checked(plan, state) do
    with {:ok, client} <- client(state) do
      result =
        each(places(), fn place ->
          with :ok <- Image.usable(client, place),
               {:ok, %{aliases: aliases}} <- Image.find(client, place),
               nil <- place.id && Enum.find(plan.names, &(aliases[&1] && not aliases[&1].ours)) do
            {:ok, place}
          else
            {:error, reason} -> {:error, {:incus, {place.name, reason}}}
            name -> {:error, {:alias_taken, place.name, name}}
          end
        end)

      with {:ok, places} <- result, do: {:ok, client, places}
    end
  end

  defp client(state) do
    {module, function, args} = state.client

    with {:error, _reason} <- apply(module, function, args),
         do: {:error, {:incus, :unavailable}}
  end

  # The project `default` first. It can be one of the agent projects.
  defp places do
    open =
      Repo.all(
        from p in Macus.Access.Project,
          where: p.current_state == "active",
          order_by: p.name,
          select: %{name: p.name, id: p.id}
      )

    default = Image.default()

    [
      Enum.find(open, default, &(&1.name == default.name))
      | Enum.reject(open, &(&1.name == default.name))
    ]
  end

  defp each(items, fun) do
    result =
      Enum.reduce_while(items, [], fn item, done ->
        case fun.(item) do
          :ok -> {:cont, done}
          {:ok, result} -> {:cont, [result | done]}
          error -> {:halt, error}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end

  # Steps 3 and 4.

  defp applied(plan, state) do
    with true <-
           (Images.current() == plan.current and
              Enum.sort(Map.keys(Images.agents())) == plan.agents) || {:error, :images_changed},
         {:ok, client, places} <- checked(plan, state),
         {:ok, ids} <- Images.begin!(state.uid, plan.images) do
      confirmed = Map.take(plan, [:names, :agents])

      with {:ok, copied} <- copy(client, plan.images, places),
           {:ok, :ok} <- Images.take!(state.uid, ids, Map.put(confirmed, :copied, copied)) do
        SeedDelivery.kick(state.state)
        {:ok, plan.names}
      else
        {:error, reason} ->
          Images.fail!(ids)
          gone = Images.gone()
          for place <- places, do: sweep(client, place, gone)
          {:error, if(reason == :changed, do: :images_changed, else: reason)}
      end
    end
  end

  # Returns those fingerprints that are in Incus because of Macus.
  defp copy(client, images, places) do
    limit = now() + @copy_ms
    pairs = for image <- images, place <- places, do: {image, place}

    copied =
      each(pairs, fn {%{name: name, version: %{fingerprint: fingerprint}}, place} ->
        from = if place.name == Image.default().name, do: :server, else: :incus

        with {:error, reason} <-
               Image.copy(client, place, fingerprint, {from, max(limit - now(), 1)}),
             do: {:error, {:not_copied, name, place.name, reason}}
      end)

    with {:ok, _} <- copied do
      case Image.find(client, hd(places)) do
        {:ok, %{images: there}} -> {:ok, for({print, %{ours: true}} <- there, do: print)}
        {:error, reason} -> {:error, {:incus, {hd(places).name, reason}}}
      end
    end
  end

  # Steps 5 and 7.

  defp compared({fingerprints, current, places, gone} = key, state) do
    # From now on a project that Macus opens gets these too.
    Images.listed!(fingerprints)
    images = Enum.filter(current, &(&1.fingerprint in fingerprints))

    lacking =
      case client(state) do
        {:ok, client} ->
          for place <- places, image <- brought(client, place, images, gone), do: {image, place}

        _ ->
          for place <- places, image <- images, do: {image, place}
      end

    lacking =
      Enum.group_by(
        lacking,
        fn {image, _place} -> {image.name, image.fingerprint} end,
        fn {_image, place} -> place.name end
      )

    done = if lacking == %{}, do: {key, now()}

    publish(%{state | done: done}, %{
      listed: fingerprints,
      places: Enum.map(places, & &1.name),
      lacking: lacking
    })
  end

  # The images that `place` still lacks afterwards, or whose name means something else.
  defp brought(client, place, images, gone) do
    case Image.find(client, place) do
      {:ok, found} ->
        lacking =
          for image <- images, bring(client, place, found, image) != :ok, do: image

        sweep(client, place, gone)
        lacking

      _ ->
        images
    end
  end

  defp bring(client, place, found, %{name: name, fingerprint: fingerprint}) do
    with :ok <- held(client, place, found, fingerprint),
         # The owner can have removed it just now.
         true <- Enum.any?(Images.current(), &still?(&1, name, fingerprint)) || :ok do
      cond do
        place.id == nil -> :ok
        match?(%{ours: true, target: ^fingerprint}, found.aliases[name]) -> :ok
        true -> Image.name(client, place, name, fingerprint)
      end
    end
  end

  defp still?(image, name, fingerprint),
    do: image.name == name and image.fingerprint == fingerprint

  # Without the image server.
  defp held(client, place, found, fingerprint) do
    if found.images[fingerprint],
      do: :ok,
      else: Image.copy(client, place, fingerprint, {:incus, 60_000})
  end

  defp sweep(client, place, gone) do
    with {:ok, %{images: images, aliases: aliases}} <- Image.find(client, place) do
      names = for name <- gone.names, place.id, match?(%{ours: true}, aliases[name]), do: name
      for name <- names, do: Image.unname(client, place, name)

      for fingerprint <- gone.fingerprints,
          %{ours: true, aliases: left} <- [images[fingerprint]],
          Enum.all?(left, &aliases[&1].ours),
          do: Image.delete(client, place, fingerprint)
    end

    :ok
  end
end
