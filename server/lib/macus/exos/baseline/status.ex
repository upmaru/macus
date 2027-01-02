defmodule Macus.ExOS.Baseline.Status do
  @moduledoc """
  What the owner is told about the list for exOS, which is the baseline of its policy
  (`Macus.ExOS.Baseline`), as design decision 8 of `deliver-exos-baseline` says.

  Only the owner gets it, on the control socket. It names projects, images and entries of
  the owner, so neither public health nor any answer to a token has a part of it.

  ## What is shown

  `state` has the word of exOS, asked for at that moment:

    * `active`: exOS uses the list that Macus made last.
    * `waiting`: it does not, and has not refused it.
    * `refused`: it does not take it (`reason`), and a higher revision is no help.
    * `unsupported`: this appliance takes none.
    * `unknown`: there was no answer that says it, or the host of the data disk is not
      verified.
    * `off`: the runtime does not run.

  `problems` are what the owner has to know or do, and `notes` the rest. Each has a `code`
  and a `message`, and can have `commands`. What is not known is said, and never left out.

  `waiting` and `unknown` are problems only after a minute, because every start is like
  that for a moment. With another host, or before that is checked, `Macus.Incus.Access` and
  `Macus.ExOS.Identity` name the problem.

  While agents use the direct path, exOS decides nothing for them. Then a missing image, a
  profile without a disk and a VM without room are only notes. They show what would be
  missing after the switch.
  """

  alias Macus.{Configuration, Incus, Runtime, Store}
  alias Macus.Access.Projects
  alias Macus.ExOS.{BaselineDelivery, SeedDelivery}
  alias Macus.Store.{ExOSBaselines, WorkloadRoutes}

  # The owner's commands wait 10 seconds for everything together.
  @ask_ms 3_000
  @all_ms 7_500
  @patience_ms 60_000
  @mib 1_048_576
  @gib 1024 * @mib

  @type entry :: %{required(String.t()) => String.t() | [String.t()]}

  @doc """
  What the owner sees, or nil if this Macus sends exOS no list. Runs in the caller's
  `Macus.Store.run/2`.
  """
  @spec show(Configuration.t(), non_neg_integer()) :: map() | nil
  def show(state, uid) do
    with %{client: client, seen: seen} <- BaselineDelivery.registered(state) do
      open = Projects.list()
      last = ExOSBaselines.last()

      found =
        together(state,
          look: {:unknown, fn -> look(state, client) end},
          covered: {[], fn -> Incus.Access.covered(state) end},
          use: {:unknown, fn -> Incus.Usage.read(state, uid, (last && last.projects) || []) end},
          profiles: {:unknown, fn -> Incus.Profile.check(state, uid, open, all_ms: @ask_ms) end}
        )

      # Macus can have made another one while we asked. The answers are not about that one.
      now = ExOSBaselines.last()
      found = if same?(now, last), do: found, else: %{found | look: later(found.look)}
      last = now
      images = Incus.Images.show(state)
      exos? = WorkloadRoutes.current() == "exos"
      active? = found.look == :active and last != nil
      usable = if active?, do: for(n <- open, n in last.projects, n in found.covered, do: n)
      size = if active?, do: last.size
      use = with {:ok, use} <- found.use, true <- active?, do: use, else: (_ -> nil)

      lines =
        List.flatten([
          state(found.look, seen),
          entries(ExOSBaselines.waiting(), ExOSBaselines.outside()),
          if(found.look in [:off, :unknown, :unverified, :unsupported],
            do: [],
            else: [images(images, exos?), profiles(found.profiles, open, exos?)]
          ),
          if(active?,
            do: [usable(usable, open, images, exos?), room(size, use, exos?)],
            else: []
          )
        ])

      %{
        "state" => word(found.look),
        "reason" => with({:refused, reason} <- found.look, do: reason, else: (_ -> nil)),
        "projects" => usable || [],
        "images" => if(active?, do: ready(images), else: []),
        "limits" => size,
        "use" => use && Map.new(use, fn {name, value} -> {to_string(name), value} end),
        "problems" => for({:problem, entry} <- lines, do: entry),
        "notes" => for({:note, entry} <- lines, do: entry)
      }
    end
  end

  @doc """
  What the switch of agents to exOS still needs here: `:exos_baseline` until exOS uses the
  list that Macus made last, and that has every agent project, also one that Macus still
  opens. An image is no condition, because agents can also only look.
  """
  @spec missing(Configuration.t()) :: [:exos_baseline]
  def missing(state) do
    ready? =
      Store.run(state, fn ->
        with %{client: client} <- BaselineDelivery.registered(state),
             %{projects: projects} = last <- ExOSBaselines.last(),
             :active <- look(state, client),
             true <- same?(ExOSBaselines.last(), last) do
          Projects.list(:certificate) -- projects == []
        else
          _ -> false
        end
      end)

    if ready? == true, do: [], else: [:exos_baseline]
  end

  # Nothing that the VM says counts unless the host of its disk was verified before the
  # question and has been since.
  defp look(state, client) do
    before = SeedDelivery.verification(state)

    found =
      case before do
        {:ok, _reference} -> BaselineDelivery.look(state, client, @ask_ms)
        _ -> if Runtime.stopped?(client, @ask_ms), do: :off, else: :unverified
      end

    if SeedDelivery.verification(state) == before, do: found, else: :unverified
  end

  defp same?(%{id: id}, %{id: id}), do: true
  defp same?(one, other), do: one == other

  defp later(:active), do: :waiting
  defp later(found), do: found

  # Each question by itself, so that one without an answer does not hold up the others.
  defp together(state, questions) do
    tasks =
      for {name, {otherwise, fun}} <- questions do
        {Task.async(fn -> asked(state, fun, otherwise) end), {name, otherwise}}
      end

    answers =
      tasks |> Enum.map(&elem(&1, 0)) |> Task.yield_many(timeout: @all_ms, on_timeout: :kill_task)

    for {{_task, answer}, {_, {name, otherwise}}} <- Enum.zip(answers, tasks), into: %{} do
      with {:ok, found} <- answer, do: {name, found}, else: (_ -> {name, otherwise})
    end
  end

  defp asked(state, fun, otherwise) do
    with {:error, :store_unavailable} <- Store.run(state, fun), do: otherwise
  catch
    _, _ -> otherwise
  end

  defp word({:refused, _reason}), do: "refused"
  defp word(:unverified), do: "unknown"
  defp word(word), do: to_string(word)

  # Whether exOS has the list.

  defp state(:waiting, seen) do
    if longer?(seen, "waiting") do
      problem(
        "waiting",
        "Agents can do nothing in exOS yet, because it has not taken your list. Run macus runtime restart."
      )
    else
      note("waiting", "exOS has not taken your list yet. This can take a minute.")
    end
  end

  defp state(:unknown, seen) do
    if longer?(seen, "unknown") do
      problem(
        "unknown",
        "It is not known whether exOS uses your list, because the VM does not say so. Run macus runtime restart."
      )
    else
      note("unknown", "It is not known yet whether exOS uses your list.")
    end
  end

  defp state(:unverified, _seen) do
    note(
      "unverified",
      "It is not known whether exOS uses your list, because Macus has not verified the host of the data disk."
    )
  end

  defp state({:refused, reason}, _seen) do
    problem(
      "refused",
      "exOS refuses your list: #{reason}. Agents get nothing new there. Look at the log of exOS."
    )
  end

  defp state(:unsupported, _seen) do
    problem(
      "unsupported",
      "This appliance cannot take your list, so agents can do nothing in exOS. Run macus runtime upgrade."
    )
  end

  defp state(_active_or_off, _seen), do: []

  defp longer?({word, since}, word),
    do: System.monotonic_time(:millisecond) - since >= @patience_ms

  defp longer?(_seen, _word), do: false

  # What the owner wrote into exOS's policy themselves.

  defp entries(waiting, outside) do
    for(one <- waiting, do: stays(one)) ++ beyond(outside)
  end

  defp stays(%{kind: "project", value: name, entries: entries}) do
    problem(
      "project_named",
      "#{name} is closed to your agents. It stays on the list of exOS, because your own #{named(entries)} still #{names(entries)} it. Take the project out of that entry."
    )
  end

  defp stays(%{kind: "image", value: fingerprint, entries: entries}) do
    problem(
      "image_named",
      "Agents may not use the image version #{String.slice(fingerprint, 0, 12)} any more. It stays on the list of exOS, because your own #{named(entries)} still #{names(entries)} it. Take the version out of that entry."
    )
  end

  defp stays(%{kind: "limit", value: limit, entries: entries}) do
    problem(
      "limit_named",
      "exOS still allows one container more #{resource(limit)} than your VM has for it, because your own #{named(entries)} #{names(entries)} that much. Lower the limit in that entry."
    )
  end

  defp resource("cpu"), do: "CPUs"
  defp resource("memory_bytes"), do: "memory"
  defp resource("disk_bytes"), do: "disk"

  defp named([entry]), do: "entry " <> entry
  defp named(entries), do: "entries " <> Enum.join(entries, ", ")
  defp names([_entry]), do: "names"
  defp names(_entries), do: "name"

  defp beyond([]) do
    if ExOSBaselines.outside_refused?() do
      problem(
        "entry_beyond",
        "exOS did not take the last changes for your agents, because an entry goes beyond your list. It is not known which one. If you wrote entries into the policy of exOS yourself, correct them."
      )
    else
      []
    end
  end

  defp beyond(outside) do
    entries = outside |> Enum.flat_map(& &1.entries) |> Enum.uniq() |> Enum.sort() |> Enum.take(3)
    goes = if match?([_], entries), do: "goes", else: "go"

    problem(
      "entry_beyond",
      "exOS takes no changes for your agents, because your own #{named(entries)} #{goes} beyond your list. Correct that entry."
    )
  end

  # What agents can do there.

  defp images({:ok, []}, exos?) do
    line(
      exos?,
      "no_image",
      "Agents can create nothing in exOS, because you have allowed no image. Allow one with macus mcp client images add, for example debian/13."
    )
  end

  defp images({:ok, _images}, _exos?), do: []

  defp images({:error, _reason}, exos?) do
    line(
      exos?,
      "images_unknown",
      "It is not known which images agents can use in exOS. Check with macus services inspect that Macus's server runs."
    )
  end

  defp profiles(:unknown, open, exos?), do: not_known(open, exos?)

  defp profiles(findings, _open, exos?) do
    {unknown, not_ready} = Enum.split_with(findings, &(&1["state"] == "unknown"))

    for(one <- not_ready, do: profile(one, exos?)) ++
      not_known(Enum.map(unknown, & &1["project"]), exos?)
  end

  defp not_known([], _exos?), do: []

  defp not_known(names, exos?) do
    line(
      exos?,
      "profiles_unknown",
      "It is not known whether agents can create in: #{Enum.join(names, ", ")}. Incus gave no clear answer."
    )
  end

  defp profile(%{"project" => name} = finding, exos?) do
    why = Enum.map_join(finding["problems"], " ", & &1["message"])
    more = %{"project" => name, "commands" => finding["commands"]}
    line(exos?, "project_not_ready", "Agents cannot create in #{name}. #{why}", more)
  end

  defp usable([], [], _images, _exos?),
    do: note("active", "exOS has your list. You have named no project for agents.")

  defp usable([], _open, _images, _exos?) do
    note(
      "active",
      "exOS has your list, but it is not known whether agents can use it in a project yet."
    )
  end

  defp usable(usable, open, images, exos?) do
    words = if exos?, do: "Agents can use exOS in", else: "exOS is ready for agents in"
    late = open -- usable

    [
      note("active", "#{words}: #{Enum.join(usable, ", ")}." <> with_images(images)),
      if(late != [],
        do: note("late", "exOS is not ready yet in: #{Enum.join(late, ", ")}."),
        else: []
      )
    ]
  end

  defp with_images(images) do
    late = with {:ok, all} <- images, do: for(%{waiting: w, name: n} <- all, w != nil, do: n)

    case {ready(images), late} do
      {[], [_ | _]} ->
        " No image is ready yet: #{Enum.join(late, ", ")}."

      {[], _none_or_not_known} ->
        ""

      {ready, []} ->
        " Images: #{Enum.join(ready, ", ")}."

      {ready, late} ->
        " Images: #{Enum.join(ready, ", ")}. Not ready yet: #{Enum.join(late, ", ")}."
    end
  end

  defp ready({:ok, images}), do: for(%{waiting: nil, name: name} <- images, do: name)
  defp ready(_error), do: []

  # How much the VM has for them (design decision 7).

  defp room(size, use, exos?) do
    [
      note("limits", limits(size) <> " " <> used(use)),
      if(use, do: [full("memory", size, use, exos?), full("disk", size, use, exos?)], else: [])
    ]
  end

  defp limits(%{"cpu" => cpus, "memory_bytes" => memory, "disk_bytes" => disk}) do
    cpus = if cpus == 1, do: "1 CPU", else: "#{cpus} CPUs"

    "All containers in the projects of agents may have #{most(memory)} of memory and #{most(disk)} of disk together, and one of them up to #{cpus}."
  end

  defp used(nil), do: "It is not known how much they have now."

  defp used(%{memory_bytes: 0, disk_bytes: 0, unlimited: 0}), do: "They have nothing now."

  defp used(use) do
    "They have #{least(use.memory_bytes)} of memory and #{least(use.disk_bytes)} of disk now." <>
      case use.unlimited do
        0 -> ""
        1 -> " One has no fixed limits and is not counted."
        many -> " #{many} have no fixed limits and are not counted."
      end
  end

  defp full("memory", %{"memory_bytes" => most}, %{memory_bytes: now}, exos?) when now > most do
    line(
      exos?,
      "memory_full",
      "The containers in the projects of agents have #{least(now)} of memory, and your VM has only #{most(most)} for them. Nothing is stopped, but exOS refuses each new container until there is room. Stop some, or give the VM more memory."
    )
  end

  defp full("disk", %{"disk_bytes" => most}, %{disk_bytes: now}, exos?) when now > most do
    line(
      exos?,
      "disk_full",
      "The containers in the projects of agents have #{least(now)} of disk, and your VM has only #{most(most)} for them. Nothing is stopped, but exOS refuses each new container until there is room. Delete some that you do not need."
    )
  end

  defp full(_what, _size, _use, _exos?), do: []

  # A limit is never shown too high, and what is there never too low.
  defp most(bytes), do: shown(bytes, &div(&1, &2))
  defp least(bytes), do: shown(bytes, &div(&1 + &2 - 1, &2))

  defp shown(bytes, parts) when bytes < @gib, do: "#{parts.(bytes, @mib)} MiB"

  defp shown(bytes, parts) do
    hundredths = parts.(bytes * 100, @gib)
    rest = hundredths |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")

    case String.trim_trailing(rest, "0") do
      "" -> "#{div(hundredths, 100)} GiB"
      rest -> "#{div(hundredths, 100)}.#{rest} GiB"
    end
  end

  defp line(exos?, code, message, more \\ %{}) do
    {kind, entry} = problem(code, message)
    {if(exos?, do: kind, else: :note), Map.merge(entry, more)}
  end

  defp problem(code, message), do: {:problem, %{"code" => code, "message" => message}}
  defp note(code, message), do: {:note, %{"code" => code, "message" => message}}
end
