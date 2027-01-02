defmodule Macus.Access.Images do
  @moduledoc """
  The images that the owner allowed for agents (`Macus.Access.Image`), and the exact
  versions of them (`Macus.Access.ImageVersion`).

  The owner chooses by name, and only the owner takes a newer version.
  `Macus.Incus.Images` looks it up, and calls `begin!/2` before Incus gets
  it. Then `take!/3` makes it the one that counts, once every project has it, or
  `fail!/1` ends it. So no policy names a version that a project lacks.

  `take!/3` is also where the owner's confirmation gets into the agreements of the
  agents that it named (`Macus.Access.Grant`, `images`). exOS has it only after the
  baseline has the version (`Macus.ExOS.OwnerGrants`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`. Those with a `!` change something, each in one transaction.
  """

  import Ecto.Query

  alias Macus.Access.{Grant, Grants, Image, ImageVersion}
  alias Macus.Access.Images.Catalog
  alias Macus.{Repo, Store}
  alias Macus.Store.{Actor, Event, Governed, WorkloadRoutes}

  @most 16
  # As the image server writes them, such as `debian/13` or `alpine/3.23/cloud`.
  @name ~r/\A[a-z0-9][a-z0-9._+-]*(\/[a-z0-9][a-z0-9._+-]*)*\z/i

  @typedoc "A version that the owner was shown, with the name that it gets."
  @type pick :: %{name: String.t(), version: Catalog.version()}

  @doc "The most names that are possible."
  @spec most() :: pos_integer()
  def most, do: @most

  @doc "Whether `name` can be the name of an image."
  @spec name?(term()) :: boolean()
  def name?(name), do: is_binary(name) and byte_size(name) <= 64 and name =~ @name

  @doc """
  The name of each allowed image with the fingerprint of the version that the name
  means now, sorted by name. That is the newest one of which `listed!/1` recorded that
  exOS has it in its baseline, so after an update it is the earlier one for a while. An
  image without such a version is not there yet, and one that the owner removed not any
  more, although exOS can still have its versions.
  """
  @spec allowed() :: [{String.t(), String.t()}]
  def allowed do
    from([v, i] in active(),
      where: v.id in subquery(named()),
      order_by: [i.name, desc: v.id],
      select: {i.name, v.fingerprint}
    )
    |> Repo.all()
    |> Enum.uniq_by(&elem(&1, 0))
  end

  # The versions of the allowed images that a baseline lists.
  defp active do
    from v in ImageVersion,
      join: i in assoc(v, :agent_image),
      where: v.current_state in ["current", "previous"] and i.current_state == "active"
  end

  defp named, do: from(e in Event.of(ImageVersion), where: e.name == "list", select: e.record_id)

  @doc """
  Records that exOS uses a baseline with the versions `fingerprints`, for each present
  version of an image that is one of them. From then on its name means it.
  """
  @spec listed!([String.t()]) :: :ok
  def listed!(fingerprints) do
    Repo.transaction(fn ->
      new =
        from [v, _i] in active(),
          where: v.current_state == "current" and v.fingerprint in ^fingerprints,
          where: v.id not in subquery(named())

      for version <- Repo.all(new), do: move!(version, Actor.system(), "list")
    end)

    :ok
  end

  @doc "The allowed images with their present versions, sorted by name."
  @spec current() :: [
          %{name: String.t(), fingerprint: String.t(), released_at: DateTime.t()}
        ]
  def current do
    Repo.all(
      from v in ImageVersion,
        join: i in assoc(v, :agent_image),
        where: v.current_state == "current" and i.current_state == "active",
        order_by: i.name,
        select: %{name: i.name, fingerprint: v.fingerprint, released_at: v.released_at}
    )
  end

  @doc """
  Whether `version` of the server is newer than the one that `name` means now. An
  earlier one is not, and neither is one that exOS can still have from before.
  """
  @spec newer?(String.t(), Catalog.version()) :: boolean()
  def newer?(name, version) do
    listed =
      Repo.all(from [v, i] in active(), where: i.name == ^name)

    Enum.all?(listed, fn listed ->
      listed.fingerprint != version.fingerprint and
        DateTime.compare(listed.released_at, version.released_at) != :gt
    end)
  end

  @doc "The agents that may ask for changes, each with the images in its agreement."
  @spec agents() :: %{String.t() => [String.t()]}
  def agents, do: Map.new(agreements(), &{&1.principal, &1.images})

  defp agreements do
    for %{access: "changes", current_state: "active"} = grant <- Grants.open(),
        Grants.agreed?(grant.principal),
        do: grant
  end

  @doc """
  The names that no agent gets any more, and the versions that no list names and no
  command is copying. What Macus made for them can go (`Macus.Incus.Images`).
  """
  @spec gone() :: %{names: [String.t()], fingerprints: [String.t()]}
  def gone do
    names =
      Repo.all(from i in Image, distinct: true, select: {i.name, i.current_state == "active"})

    prints =
      Repo.all(
        from v in ImageVersion,
          distinct: true,
          select: {v.fingerprint, v.current_state not in ["dropped", "failed"]}
      )

    %{names: ended(names), fingerprints: ended(prints)}
  end

  # The same value can have several records.
  defp ended(values) do
    for({value, false} <- values, do: value) -- for {value, true} <- values, do: value
  end

  @doc """
  Records that Incus gets the versions of `picks`, as the owner of `uid` confirmed it.
  Returns the numbers of the versions. At most #{@most} names are possible.
  """
  @spec begin!(non_neg_integer(), [pick()]) ::
          {:ok, [pos_integer()]} | {:error, :no_owner_actor | :too_many_images}
  def begin!(uid, picks) do
    as_owner(uid, fn owner ->
      ids = for pick <- picks, do: copying!(image!(pick.name, owner), pick.version, owner)

      count = Repo.aggregate(from(i in Image, where: i.current_state == "active"), :count)
      if count > @most, do: Repo.rollback(:too_many_images)
      ids
    end)
  end

  defp image!(name, owner) do
    with nil <- Repo.get_by(Image, name: name, current_state: "active") do
      image = Repo.insert!(%Image{name: name})
      {:ok, _event} = Governed.created(image, owner, "add")
      image
    end
  end

  defp copying!(image, version, owner) do
    record =
      Repo.insert!(%ImageVersion{
        agent_image_id: image.id,
        fingerprint: version.fingerprint,
        released_at: version.released_at
      })

    {:ok, _event} = Governed.created(record, owner, "copy")
    record.id
  end

  @doc """
  Makes the versions of the numbers `ids` those that their names mean, and adds `names`
  to the agreement of each of `agents`. `copied` are the fingerprints that are in
  Incus because of Macus.

  `{:error, :changed}`, and nothing is recorded: one of the images was removed
  meanwhile, or other agents may ask for changes now than the owner was told.
  """
  @spec take!(non_neg_integer(), [pos_integer()], %{
          names: [String.t()],
          agents: [String.t()],
          copied: [String.t()]
        }) :: {:ok, :ok} | {:error, :no_owner_actor | :changed}
  def take!(uid, ids, confirmed) do
    as_owner(uid, fn owner ->
      for id <- ids do
        version = Repo.get!(ImageVersion, id)

        with %{} = current <-
               Repo.get_by(ImageVersion,
                 agent_image_id: version.agent_image_id,
                 current_state: "current"
               ),
             do: move!(current, owner, "replace")

        move!(version, owner, "take", %{copied: version.fingerprint in confirmed.copied})
      end

      widen!(confirmed, owner)
      :ok
    end)
  end

  defp widen!(confirmed, owner) do
    agreements = agreements()

    if Enum.sort(Enum.map(agreements, & &1.principal)) != Enum.sort(confirmed.agents),
      do: Repo.rollback(:changed)

    # Only the names of images that were not removed.
    allowed = Enum.map(current(), & &1.name)
    if confirmed.names -- allowed != [], do: Repo.rollback(:changed)

    for grant <- agreements,
        [_ | _] = new <- [confirmed.names -- grant.images],
        do: move!(grant, owner, "widen", %{images: Enum.sort(grant.images ++ new)})
  end

  @doc """
  Ends the versions of the numbers `ids` that are still being copied, without any other
  change. An image that has never had a version goes too.
  """
  @spec fail!([pos_integer()]) :: :ok
  def fail!(ids) do
    Repo.transaction(fn ->
      for id <- ids, %{current_state: "copying"} = version <- [Repo.get!(ImageVersion, id)] do
        move!(version, Actor.system(), "fail")
        image = Repo.get!(Image, version.agent_image_id)

        had? =
          Repo.exists?(
            from v in ImageVersion,
              where: v.agent_image_id == ^image.id and v.current_state != "failed"
          )

        if image.current_state == "active" and not had?,
          do: move!(image, Actor.system(), "remove")
      end
    end)

    :ok
  end

  @doc "Ends what a stopped server was copying. Nobody confirmed that it goes on later."
  @spec abandon!() :: :ok
  def abandon! do
    fail!(Repo.all(from v in ImageVersion, where: v.current_state == "copying", select: v.id))
  end

  @doc """
  Takes the image `name` away from all agents, as the owner of `uid`. It leaves the
  agreements at once, and the owner grants and the baseline follow (`leaving/0`).
  """
  @spec remove!(non_neg_integer(), term()) ::
          {:ok, String.t()} | {:error, :no_owner_actor | :unknown_image}
  def remove!(uid, name) do
    as_owner(uid, fn owner ->
      image =
        (is_binary(name) && Repo.get_by(Image, name: name, current_state: "active")) ||
          Repo.rollback(:unknown_image)

      move!(image, owner, "remove")

      for %Grant{access: "changes", current_state: state, images: images} = grant <- Grants.open(),
          state in ["requested", "active"] and name in images,
          do: move!(grant, owner, "narrow", %{images: images -- [name]})

      name
    end)
  end

  @doc """
  The names that the owner removed and that exOS can still allow, sorted, while agents use
  exOS. Its owner grants name a version that no allowed image has too, or Macus does not
  know whether they do. One that the owner allowed again with another version is there too.
  """
  @spec leaving() :: [String.t()]
  def leaving do
    kept = Repo.all(from [v, _i] in active(), select: v.fingerprint)

    removed =
      Repo.all(
        from v in ImageVersion,
          join: i in assoc(v, :agent_image),
          where: v.current_state in ["current", "previous"] and i.current_state != "active",
          where: v.fingerprint not in ^kept,
          select: {i.name, v.fingerprint}
      )

    there? = in_grants()
    names = for {name, print} <- removed, there?.(print), do: name
    names |> Enum.uniq() |> Enum.sort()
  end

  defp in_grants do
    document = Store.OwnerGrants.active()

    cond do
      WorkloadRoutes.current() != "exos" -> fn _print -> false end
      document == nil or Store.OwnerGrants.open?() -> fn _print -> true end
      true -> &is_map_key(document.names["images"] || %{}, &1)
    end
  end

  @doc """
  The allowed images that have a version of the removed image `name` too. Two names of the
  image server can mean the same one.
  """
  @spec same(String.t()) :: [String.t()]
  def same(name) do
    removed =
      from v in ImageVersion,
        join: i in assoc(v, :agent_image),
        where: i.name == ^name and i.current_state != "active",
        where: v.current_state in ["current", "previous"],
        select: v.fingerprint

    Repo.all(
      from [v, i] in active(),
        where: v.fingerprint in subquery(removed),
        distinct: true,
        order_by: i.name,
        select: i.name
    )
  end

  defp as_owner(uid, fun) do
    case Actor.owner(uid) do
      nil -> {:error, :no_owner_actor}
      owner -> Repo.transaction(fn -> fun.(owner) end)
    end
  end

  defp move!(record, actor, event, fields \\ %{}) do
    {:ok, record} = Governed.transition(record, actor, event, fields)
    record
  end
end
