defmodule Macus.Incus.Project do
  @moduledoc """
  Makes the project of an `opening` record (`Macus.Access.Project`) in Incus, as
  step 2 of design decision 4 of `add-agent-repo-projects` says, and takes the one of a
  cancelled opening away again.

  `make/2` and `unmake/2` look at Incus first and do only what is missing. So after a
  stop at any point the same call goes on, and there is no list of finished steps. They
  send each request once and then look again, whatever the answer was: a request without
  an answer can have been accepted. If it changed nothing, the call ends, and the next
  one starts with looking again. Before each request they ask the store whether it is
  still wanted.

  ## What it makes

    * The project, restricted, with its own images and profiles and only the network
      `incusbr0`. The mark `user.macus.agent-project` has the number of the record.
    * In its profile `default` a root disk of 2 GiB in the pool `default`, and a network
      card.
    * Each image that the owner allows, in the version that its name means now, with the
      name as its alias. Incus takes it from another of its projects and connects to no
      server, so the version has to be in Incus already.

  ## What it leaves alone

  A project of the same name without the mark, or with another number, is not Macus's.
  Nothing in it is read or changed. In a project of its own, Macus adds what is missing
  and overwrites nothing: a setting that somebody changed ends the call and is named.

  `unmake/2` deletes only a project in which there is nothing but what Macus made. With
  an instance, a volume, another image or another setting in it, all of it stays. It
  never uses the `force` of Incus, so Incus refuses too if something came in between.

  The address of the repository gets into no request and no error. An error can have a
  name from the settings in Incus, but no value.

  Both run in the caller's `Macus.Store.run/2` and need a client of the owner's.
  `Macus.Access.Opening` calls them, one after another. Two calls for one project at the
  same time do no harm, but one of them can end with an error.
  """

  alias Macus.Access.{Images, Projects}
  alias Macus.Repo
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Model, Operation, Response}

  @mark "user.macus.agent-project"
  @description "Made by Macus for agents"
  @wait_ms 60_000

  @config %{
    "features.images" => "true",
    "features.profiles" => "true",
    "features.storage.volumes" => "true",
    "features.storage.buckets" => "true",
    "features.networks" => "false",
    "restricted" => "true",
    "restricted.networks.access" => "incusbr0"
  }

  @devices %{
    "root" => %{"type" => "disk", "path" => "/", "pool" => "default", "size" => "2GiB"},
    "eth0" => %{"type" => "nic", "network" => "incusbr0", "name" => "eth0"}
  }

  # What the baseline allows in a profile besides the two devices.
  @limits ["limits.cpu", "limits.memory"]

  @typedoc "What Macus was doing. An image is named as the owner knows it."
  @type step :: :project | :profile | {:image, String.t()}

  @typedoc """
    * `:unavailable`: Incus gave no answer that Macus understands. Later it can.
    * `:not_done`: Incus was asked, and it is not there. For an image, Incus may not
      have this version in any project.
    * `:foreign`: a project of this name is there without Macus's mark.
    * `:other_number`: one is there with the mark of another record.
    * `{:changed, name}`: this setting, device or alias is not the one of Macus.
  """
  @type reason ::
          :unavailable | :not_done | :foreign | :other_number | {:changed, String.t()}

  @doc """
  Makes what is missing of the project with the number `id`. `{:error, :not_opening}`:
  the record is not `opening`, or it was cancelled meanwhile.
  """
  @spec make(Incus.t(), pos_integer()) :: :ok | {:error, :not_opening | {step(), reason()}}
  def make(%Incus{} = client, id) do
    with {:ok, %{name: name}} <- opening(id) do
      inside = Incus.project(client, name)

      with :ok <- settle(:project, id, fn -> project(client, name, id) end),
           :ok <- settle(:profile, id, fn -> profile(inside) end),
           do: images(inside, id, Images.allowed())
    end
  end

  defp opening(id) do
    case Repo.get(Macus.Access.Project, id) do
      %{current_state: "opening"} = project -> {:ok, project}
      _ -> {:error, :not_opening}
    end
  end

  @doc """
  The names of all projects that Incus has, for `Macus.Incus.Project.Name.choose/3`,
  without the one that Macus made for the record `id`.
  """
  @spec present(Incus.t(), pos_integer() | nil) :: {:ok, [String.t()]} | {:error, :unavailable}
  def present(%Incus{} = client, id) do
    with {:ok, projects} <- list(client, "GetProjects") do
      names =
        for %{"name" => name} = project <- projects,
            id == nil or get_in(project, ["config", @mark]) != Integer.to_string(id),
            do: name

      {:ok, names}
    end
  end

  defp images(inside, id, allowed) do
    Enum.reduce_while(allowed, :ok, fn {name, fingerprint}, :ok ->
      with :ok <- settle({:image, name}, id, fn -> image(inside, id, fingerprint) end),
           :ok <- settle({:image, name}, id, fn -> image_name(inside, name, fingerprint) end) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  # `look` says that it is there, why it cannot be, or how to ask for it.
  defp settle(step, id, look) do
    with {:ask, ask} <- look.(),
         {:ok, _project} <- opening(id) do
      ask.()

      case look.() do
        {:ask, _ask} -> {:error, {step, :not_done}}
        :ok -> :ok
        {:error, reason} -> {:error, {step, reason}}
      end
    else
      :ok -> :ok
      {:error, :not_opening} = error -> error
      {:error, reason} -> {:error, {step, reason}}
    end
  end

  # The project.

  defp project(client, name, id) do
    case find(client, name, id) do
      {:ok, %{"config" => config}} ->
        config |> Map.filter(fn {key, _} -> ruled?(key) end) |> only(@config)

      :absent ->
        body = %{"name" => name, "description" => @description, "config" => config(id)}
        {:ask, fn -> ask(client, "CreateProject", %{}, body: body) end}

      error ->
        error
    end
  end

  # These decide what an instance in it can reach. The rest is up to the owner.
  defp ruled?(key), do: String.starts_with?(key, ["features.", "restricted"])

  defp config(id), do: Map.put(@config, @mark, Integer.to_string(id))

  defp find(client, name, id) do
    number = Integer.to_string(id)

    case read(client, "GetProject", %{"name" => name}) do
      {:ok, %{"name" => ^name, "config" => config} = project, _etag} when is_map(config) ->
        case config do
          %{@mark => ^number} -> {:ok, project}
          %{@mark => _} -> {:error, :other_number}
          _ -> {:error, :foreign}
        end

      :absent ->
        :absent

      _ ->
        {:error, :unavailable}
    end
  end

  # The profile. Every other key or device would make exOS refuse each create.

  defp profile(inside) do
    with {:ok, %{"config" => config, "devices" => devices} = found, etag}
         when is_map(config) and is_map(devices) and etag != "" <- default_profile(inside),
         :ok <- config |> Map.drop(@limits) |> only(%{}),
         wanted = Map.merge(@devices, devices, fn _name, ours, there -> filled(ours, there) end),
         :ok <- same(wanted) do
      body = %{found | "devices" => wanted}

      if wanted == devices,
        do: :ok,
        else:
          {:ask,
           fn -> ask(inside, "UpdateProfile", %{"name" => "default"}, body: body, etag: etag) end}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :unavailable}
    end
  end

  defp default_profile(inside) do
    with {:ok, data, etag} <- read(inside, "GetProfile", %{"name" => "default"}),
         do: {:ok, Map.take(data, ["config", "description", "devices"]), etag}
  end

  defp filled(ours, there) when is_map(there), do: Map.merge(ours, there)
  defp filled(_ours, there), do: there

  # Another size of the disk is the owner's choice.
  defp same(devices), do: devices |> unsized() |> only(unsized(@devices))

  defp unsized(%{"root" => %{} = root} = devices),
    do: %{devices | "root" => Map.delete(root, "size")}

  defp unsized(devices), do: devices

  defp only(there, ours) when there == ours, do: :ok

  defp only(there, ours) do
    names = Enum.uniq(Map.keys(there) ++ Map.keys(ours))
    {:error, {:changed, names |> Enum.sort() |> Enum.find(&(there[&1] != ours[&1]))}}
  end

  # The images.

  # Incus finds the file by its fingerprint in any of its projects, and only notes that
  # it is in this one too. If there is none, `direct` without a server is a plain error.
  # The protocol that Incus takes otherwise would then use a server that is not there and
  # end the whole program (7.0.1, `imageDownload`).
  defp image(inside, id, fingerprint) do
    case read(inside, "GetImage", %{"fingerprint" => fingerprint}) do
      {:ok, %{"fingerprint" => ^fingerprint}, _etag} ->
        :ok

      :absent ->
        source = %{
          "type" => "image",
          "mode" => "pull",
          "protocol" => "direct",
          "server" => "",
          "fingerprint" => fingerprint
        }

        body = %{
          "source" => source,
          "auto_update" => false,
          "public" => false,
          "profiles" => ["default"],
          "properties" => %{@mark => Integer.to_string(id)}
        }

        {:ask, fn -> ask(inside, "CreateImage", %{}, body: body) end}

      _ ->
        {:error, :unavailable}
    end
  end

  # An alias with Macus's description was right before: the image got a newer version
  # while the project was closed.
  defp image_name(inside, name, fingerprint) do
    body = %{"target" => fingerprint, "description" => @description}

    case read(inside, "GetImageAlias", %{"name" => name}) do
      {:ok, %{"target" => ^fingerprint}, _etag} ->
        :ok

      {:ok, %{"target" => _, "description" => @description}, etag} when etag != "" ->
        {:ask,
         fn -> ask(inside, "UpdateImageAlias", %{"name" => name}, body: body, etag: etag) end}

      {:ok, %{"description" => other}, _etag} when other != @description ->
        {:error, {:changed, name}}

      :absent ->
        {:ask, fn -> ask(inside, "CreateImageAlias", %{}, body: Map.put(body, "name", name)) end}

      _ ->
        {:error, :unavailable}
    end
  end

  # A cancelled opening.

  @doc """
  Takes the project with the number `id` out of Incus after its opening was cancelled.

    * `{:ok, :gone}`: Incus has no project of this record.
    * `{:ok, :kept}`: there is something in it that Macus did not make. Nothing was
      changed. If it came in between, an image that Macus added can be gone already.
    * `{:error, :not_cancelled}`: the owner closed the project instead, or opens it
      again. Then it stays.
  """
  @spec unmake(Incus.t(), pos_integer()) ::
          {:ok, :gone | :kept} | {:error, :not_cancelled | {:project, reason()}}
  def unmake(%Incus{} = client, id) do
    with {:ok, %{name: name}} <- cancelled(id),
         do: clear(client, name, id, nil)
  end

  defp cancelled(id) do
    case Enum.find(Projects.cancelled(), &(&1.id == id)) do
      nil -> {:error, :not_cancelled}
      project -> {:ok, project}
    end
  end

  # One request for each round. Incus deletes no project that still has an image.
  defp clear(client, name, id, before) do
    inside = Incus.project(client, name)

    case contents(client, name, id) do
      {:ours, ^before} ->
        {:error, {:project, :not_done}}

      {:ours, images} ->
        with {:ok, _project} <- cancelled(id) do
          case images do
            [image | _] -> ask(inside, "DeleteImage", %{"fingerprint" => image}, [])
            [] -> ask(client, "DeleteProject", %{"name" => name}, [])
          end

          clear(client, name, id, images)
        end

      {:error, reason} ->
        {:error, {:project, reason}}

      done ->
        {:ok, done}
    end
  end

  # `{:ours, images}` only if Macus made all that is in the project.
  defp contents(client, name, id) do
    inside = Incus.project(client, name)
    config = config(id)

    with {:ok, %{"config" => ^config, "description" => @description, "used_by" => used}}
         when is_list(used) <- find(client, name, id),
         {:ok, %{"config" => none, "devices" => devices}, _etag}
         when none == %{} and devices in [%{}, @devices] <- default_profile(inside),
         {:ok, images} <- list(inside, "GetImages"),
         ours = for(image <- images, made?(image, id), do: image["fingerprint"]),
         [] <- Enum.map(used, &path/1) -- ["profiles/default" | Enum.map(ours, &"images/#{&1}")] do
      {:ours, Enum.sort(ours)}
    else
      :absent -> :gone
      {:error, reason} when reason in [:foreign, :other_number] -> :gone
      {:error, reason} -> {:error, reason}
      _ -> :kept
    end
  end

  # An alias goes away with its image, so it has to be Macus's too.
  defp made?(image, id) do
    get_in(image, ["properties", @mark]) == Integer.to_string(id) and
      Enum.all?(image["aliases"] || [], &(&1["description"] == @description))
  end

  defp path(url), do: url |> URI.parse() |> Map.get(:path) |> String.replace_prefix("/1.0/", "")

  # Requests.

  defp read(client, method, args) do
    case Incus.call(client, method, args) do
      {:ok, %Response{metadata: %Model{data: %{} = data}, etag: etag}} -> {:ok, data, etag}
      {:error, %Error{kind: :native, http_status: 404}} -> :absent
      _ -> {:error, :unavailable}
    end
  end

  defp list(client, method) do
    case Incus.call(client, method, %{}) do
      {:ok, %Response{metadata: models}} -> {:ok, Enum.map(models, & &1.data)}
      _ -> {:error, :unavailable}
    end
  end

  # The answer says nothing that looking again does not. An image takes a moment.
  defp ask(client, method, args, opts) do
    with {:ok, %Response{type: "async"} = response} <- Incus.call(client, method, args, opts),
         {:ok, operation} <- Operation.from_response(client, response),
         do: Operation.wait(operation, timeout: @wait_ms)
  end
end
