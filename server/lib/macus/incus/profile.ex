defmodule Macus.Incus.Profile do
  @moduledoc """
  Whether agents can create containers in a project that the owner made themselves, as
  design decision 2 of `deliver-exos-baseline` says.

  Each instance gets what the profile `default` of its project has. Incus gives a new
  project an empty one, without a disk and a network. exOS refuses every create if the
  profile has a setting or a device that the baseline (`Macus.ExOS.Baseline`) does not
  list.

  `check/3` only reads, in the order of the names, and changes nothing. It gives the
  commands for what is missing, and the owner runs them. What is there but not allowed
  is only named, because the owner knows why it is there. The answer can have the name
  of a setting or a device, and never a value.

  It does not look at amounts. An agent names its limits itself, and can ask for a disk
  of another size than the one in the profile. If neither has a size, exOS refuses the
  create. There is no command for that, because Incus would apply a new size in the
  profile at once to the instances that use it.

  Projects that Macus makes get their profile from `Macus.Incus.Project`.
  """

  alias Macus.{Auth, Configuration, PrivatePath}
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Connection, Context, Error, Model, Response}

  # The owner's command waits for the answer.
  @request_ms 2_000
  @all_ms 5_000

  @limits ["limits.cpu", "limits.memory"]
  @network "incusbr0"
  @servers "restricted.images.servers"

  @root "disk path=/ pool=default size=2GiB"
  @nic "nic network=#{@network} name=eth0"

  @typedoc """
  One project that is not ready.

    * `state`: `not_ready`, or `unknown` if Incus gave no answer that Macus understands.
      Then it is not known whether anything is wrong.
    * `problems`: each with a `code` and a `message`.
    * `commands`: what adds the missing parts, for the owner's own Incus client.
  """
  @type finding :: %{required(String.t()) => String.t() | [map()] | [String.t()]}

  @doc """
  The projects of `names` in which agents cannot create, or of which that is not known.
  After `:all_ms` (5 seconds) no other one is read.
  """
  @spec check(Configuration.t(), non_neg_integer(), [String.t()], keyword()) :: [finding()]
  def check(state, uid, names, opts \\ [])
  def check(_state, _uid, [], _opts), do: []

  def check(state, uid, names, opts) do
    deadline = now() + Keyword.get(opts, :all_ms, @all_ms)

    case connect(state, uid, @request_ms) do
      {:ok, client} ->
        for name <- names,
            result = if(now() < deadline, do: problems(client, name), else: :unknown),
            result != [],
            do: finding(name, result)

      {:error, _error} ->
        for name <- names, do: finding(name, :unknown)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc "The owner's Incus, where each request waits `timeout` ms."
  @spec connect(Configuration.t(), non_neg_integer(), pos_integer()) ::
          {:ok, Incus.t()} | {:error, term()}
  def connect(state, uid, timeout) do
    socket = Configuration.incus_socket(state)
    owner = {:macus, Auth.owner_key(uid)}
    ready? = fn -> PrivatePath.private_entry(socket, uid, :socket) == :ok end
    context = Context.new!(owner: owner, identity: {:macus, :owner}, ready?: ready?)
    Incus.connect(Connection.unix!(socket, owner: owner, timeout: timeout), context)
  end

  defp finding(name, :unknown),
    do: %{"project" => name, "state" => "unknown", "problems" => [], "commands" => []}

  defp finding(name, problems) do
    %{
      "project" => name,
      "state" => "not_ready",
      "problems" => for({code, text, _} <- problems, do: %{"code" => code, "message" => text}),
      # Without the remote it could reach another Incus of the owner.
      "commands" =>
        for(
          {_, _, "" <> device} <- problems,
          do: "incus profile device add macus:default #{device} --project #{name}"
        )
    }
  end

  # `{code, message, the missing device or nil}` for each.
  defp problems(client, name) do
    with {:ok, %{"config" => %{} = project}} <- read(client, "GetProject", name),
         # Every project has this profile, so without it the project has just gone.
         {:ok, %{"config" => %{} = config, "devices" => %{} = devices}} <-
           client |> Incus.project(name) |> read("GetProfile", "default") |> present() do
      settings(config) ++
        refused(devices) ++ (devices |> missing() |> own(project)) ++ servers(project)
    else
      :absent ->
        [{"no_project", "Incus has no project of this name. Make a restricted one.", nil}]

      _ ->
        :unknown
    end
  end

  defp read(client, method, name) do
    case Incus.call(client, method, %{"name" => name}) do
      {:ok, %Response{metadata: %Model{data: %{"name" => ^name} = data}}} -> {:ok, data}
      {:error, %Error{kind: :native, http_status: 404}} -> :absent
      _ -> :unknown
    end
  end

  defp present(:absent), do: :unknown
  defp present(answer), do: answer

  defp settings(config) do
    case Enum.sort(Map.keys(config) -- @limits) do
      [] ->
        []

      keys ->
        text = "Its profile has settings that exOS does not allow: #{Enum.join(keys, ", ")}."
        [{"setting", text, nil}]
    end
  end

  defp refused(devices) do
    for {name, device} <- Enum.sort(devices), what = refusal(device) do
      {"device", "Its profile has the device #{name}, #{what}.", nil}
    end
  end

  # As exOS counts a device. A restricted project also needs the pool and the network.
  defp refusal(%{"type" => "disk", "pool" => pool} = disk) when pool != "",
    do: if(String.starts_with?(disk["source"] || "", "/"), do: "a folder of the VM")

  defp refusal(%{"type" => "disk"}), do: "a disk outside the storage pools of Incus"
  defp refusal(%{"type" => "nic", "network" => @network}), do: nil
  defp refusal(%{"type" => "nic"}), do: "which does not have network=#{@network}"
  defp refusal(_device), do: "of a type that exOS does not allow"

  # One that is there and refused is not missing too.
  defp missing(devices) do
    kinds = Enum.map(Map.values(devices), &Map.take(&1, ["type", "path"]))

    disk =
      unless %{"type" => "disk", "path" => "/"} in kinds,
        do: lacking("no_disk", "disk", devices, "root", @root)

    network =
      unless Enum.any?(kinds, &(&1["type"] == "nic")),
        do: lacking("no_network", "network", devices, "eth0", @nic)

    Enum.reject([disk, network], &is_nil/1)
  end

  defp lacking(code, what, devices, name, values) do
    text = "Its profile has no #{what}."

    if Map.has_key?(devices, name),
      do: {code, "#{text} Another device has the name #{name} already.", nil},
      else: {code, text, "#{name} #{values}"}
  end

  # Such a project has the profile of the project `default`, and the commands would change
  # it there. Incus does not allow this in a restricted project.
  defp own(problems, project) do
    shared? = String.downcase(project["features.profiles"] || "") in ~w(false 0 no off)

    for {code, text, command} <- problems do
      if shared? and command,
        do: {code, text <> " It is the one of the project default. Restrict this project.", nil},
        else: {code, text, command}
    end
  end

  # An agent creates from an image that is in the project, so its create names no server.
  # Incus then refuses it for every list of servers, whatever is on it. It looks at the
  # list only in a restricted project.
  defp servers(%{@servers => servers} = project) when servers != "" do
    if String.downcase(project["restricted"] || "") in ~w(true 1 yes on) do
      text =
        "Its setting #{@servers} has a value, and Incus then refuses every create of an agent. Remove the setting."

      [{"image_servers", text, nil}]
    else
      []
    end
  end

  defp servers(_project), do: []
end
