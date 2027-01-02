defmodule Macus.Incus.Image do
  @moduledoc """
  The requests to Incus about one image for agents (`Macus.Access.Image`), each in one
  project. `Macus.Incus.Images` says which and in which order.

  `copy/4` and `name/3` look first and do only what is missing. They send a request once
  and then look again, whatever its answer was, because a request without an answer can
  have been accepted. Nothing is sent a second time.

  ## Marks

  Macus puts a mark on an image that it adds, and its description on an alias that it
  makes. What has none is the owner's and is never changed or deleted. In an agent
  project the mark is the one of `Macus.Incus.Project`, `user.macus.agent-project` with
  the number of the project. Macus also keeps each version in the project `default`,
  where an agent project that is made later finds it. There it is
  `user.macus.agent-image`. Incus takes the marks of an image along to another project,
  so only the mark that belongs to a project counts in it.

  ## From where

  Only `:server` makes Incus connect to the image server. Only a command of the owner
  asks for it, and only for `default`. With `:incus` Incus takes the image from another of
  its projects. The file is there once.

  A restricted project can have a list in `restricted.images.servers`. By the source of
  Incus 7.0.1, which nobody tried here, it then takes an image only from a server on the
  list (`AllowImageDownload`), and refuses every create from an image that it has, because
  such a create names no server (`AllowInstanceCreation`). So an agent project must have
  none (`usable/2`).
  """

  alias Macus.Access.Images.Catalog
  alias Opsmaru.Incus
  alias Opsmaru.Incus.{Error, Model, Operation, Response}

  @default "default"
  @description "Made by Macus for agents"
  @in_default {"user.macus.agent-image", "true"}
  @in_project "user.macus.agent-project"

  @typedoc "A project in Incus. `id` is the number of its record, and nil for `default`."
  @type place :: %{name: String.t(), id: pos_integer() | nil}

  @typedoc "What is in a project. `aliases` has for each name whether Macus made it."
  @type found :: %{
          images: %{String.t() => %{ours: boolean(), aliases: [String.t()]}},
          aliases: %{String.t() => %{ours: boolean(), target: String.t()}}
        }

  @typedoc """
    * `:unavailable`: Incus gave no answer that Macus understands.
    * `:missing`: Incus has no such project.
    * `:not_done`: Incus was asked, and it is not there.
    * `:taken`: an alias that Macus did not make has the name.
  """
  @type reason :: :unavailable | :missing | :not_done | :taken

  @doc "The project in which Macus keeps each version."
  @spec default() :: place()
  def default, do: %{name: @default, id: nil}

  @doc """
  Whether the setting `restricted.images.servers` of `place` lets Macus do its part:

    * `{:error, :creates_refused}`: an agent project has a list, so Incus refuses each
      create in it from an image that is there.
    * `{:error, :server_refused}`: `default` has one without the image server.
  """
  @spec usable(Incus.t(), place()) ::
          :ok | {:error, reason() | :creates_refused | :server_refused}
  def usable(client, place) do
    case read(client, "GetProject", %{"name" => place.name}) do
      {:ok, %{"config" => %{} = config}, _etag} ->
        servers = config["restricted.images.servers"] || ""
        restricted? = String.downcase(config["restricted"] || "") in ["true", "1", "yes", "on"]

        cond do
          not restricted? or servers == "" -> :ok
          place.id != nil -> {:error, :creates_refused}
          Catalog.host() in split(servers) -> :ok
          true -> {:error, :server_refused}
        end

      :absent ->
        {:error, :missing}

      _ ->
        {:error, :unavailable}
    end
  end

  defp split(servers), do: servers |> String.split(",") |> Enum.map(&String.trim/1)

  @doc "The images and aliases in `place`."
  @spec find(Incus.t(), place()) :: {:ok, found()} | {:error, reason()}
  def find(client, place) do
    case Incus.call(Incus.project(client, place.name), "GetImages", %{}) do
      {:ok, %Response{metadata: models}} when is_list(models) ->
        images = Enum.map(models, & &1.data)

        {:ok,
         %{
           images: Map.new(images, &{&1["fingerprint"], image(&1, place)}),
           aliases: for(image <- images, entry <- aliases(image), into: %{}, do: entry)
         }}

      {:error, %Error{kind: :native, http_status: 404}} ->
        {:error, :missing}

      _ ->
        {:error, :unavailable}
    end
  end

  defp image(image, place) do
    {mark, value} = mark(place)

    %{
      ours: get_in(image, ["properties", mark]) == value,
      aliases: for({name, _} <- aliases(image), do: name)
    }
  end

  defp aliases(image) do
    for %{"name" => name} = entry <- image["aliases"] || [],
        do: {name, %{ours: entry["description"] == @description, target: image["fingerprint"]}}
  end

  defp mark(%{name: @default}), do: @in_default
  defp mark(%{id: id}), do: {@in_project, Integer.to_string(id)}

  @doc """
  Adds the version `fingerprint` to `place`, with automatic updates off, and waits for it
  for `wait_ms` at most. Does nothing if it is there.
  """
  @spec copy(Incus.t(), place(), String.t(), {:incus | :server, non_neg_integer()}) ::
          :ok | {:error, reason()}
  def copy(client, place, fingerprint, {from, wait_ms}) do
    inside = Incus.project(client, place.name)

    with :absent <- there(inside, fingerprint) do
      {mark, value} = mark(place)

      body = %{
        "source" => source_of(from, fingerprint),
        "auto_update" => false,
        "public" => false,
        "profiles" => ["default"],
        "properties" => %{mark => value}
      }

      ask(inside, "CreateImage", %{}, [body: body], wait_ms)

      case there(inside, fingerprint) do
        :absent -> {:error, :not_done}
        result -> result
      end
    end
  end

  defp there(inside, fingerprint) do
    case read(inside, "GetImage", %{"fingerprint" => fingerprint}) do
      {:ok, %{"fingerprint" => ^fingerprint}, _etag} -> :ok
      :absent -> :absent
      _ -> {:error, :unavailable}
    end
  end

  # Exactly this version. Incus checks the hash of what the server sends.
  defp source_of(:server, fingerprint) do
    Map.merge(source_of(:incus, fingerprint), %{
      "protocol" => "simplestreams",
      "server" => "https://" <> Catalog.host(),
      "image_type" => "container"
    })
  end

  # As in `Macus.Incus.Project`: `direct` without a server is a plain error if no project
  # has the image.
  defp source_of(:incus, fingerprint) do
    %{
      "type" => "image",
      "mode" => "pull",
      "protocol" => "direct",
      "server" => "",
      "fingerprint" => fingerprint
    }
  end

  @doc "Lets the alias `name` in `place` mean `fingerprint`. Moves only an alias of Macus."
  @spec name(Incus.t(), place(), String.t(), String.t()) :: :ok | {:error, reason()}
  def name(client, place, name, fingerprint) do
    inside = Incus.project(client, place.name)

    with {:ask, ask} <- named(inside, name, fingerprint) do
      ask.()

      case named(inside, name, fingerprint) do
        {:ask, _ask} -> {:error, :not_done}
        result -> result
      end
    end
  end

  defp named(inside, name, fingerprint) do
    body = %{"target" => fingerprint, "description" => @description}

    case read(inside, "GetImageAlias", %{"name" => name}) do
      {:ok, %{"target" => ^fingerprint, "description" => @description}, _etag} ->
        :ok

      {:ok, %{"description" => @description}, etag} when etag != "" ->
        {:ask,
         fn -> ask(inside, "UpdateImageAlias", %{"name" => name}, body: body, etag: etag) end}

      {:ok, %{"description" => other}, _etag} when other != @description ->
        {:error, :taken}

      :absent ->
        {:ask, fn -> ask(inside, "CreateImageAlias", %{}, body: Map.put(body, "name", name)) end}

      _ ->
        {:error, :unavailable}
    end
  end

  @doc "Takes the image out of `place`, with its aliases. Another project keeps it."
  @spec delete(Incus.t(), place(), String.t()) :: :ok
  def delete(client, place, fingerprint) do
    ask(
      Incus.project(client, place.name),
      "DeleteImage",
      %{"fingerprint" => fingerprint},
      []
    )

    :ok
  end

  @doc "Takes the alias `name` out of `place`."
  @spec unname(Incus.t(), place(), String.t()) :: :ok
  def unname(client, place, name) do
    ask(Incus.project(client, place.name), "DeleteImageAlias", %{"name" => name}, [])
    :ok
  end

  defp read(client, method, args) do
    case Incus.call(client, method, args) do
      {:ok, %Response{metadata: %Model{data: %{} = data}, etag: etag}} -> {:ok, data, etag}
      {:error, %Error{kind: :native, http_status: 404}} -> :absent
      _ -> {:error, :unavailable}
    end
  end

  # The answer says nothing that looking again does not.
  defp ask(client, method, args, opts, wait_ms \\ 60_000) do
    with {:ok, %Response{type: "async"} = response} <- Incus.call(client, method, args, opts),
         {:ok, operation} <- Operation.from_response(client, response),
         do: Operation.wait(operation, timeout: wait_ms)
  end
end
