defmodule Macus.Live.Instance.Snapshot do
  @moduledoc """
  The fixed script the instance observer runs inside an instance, and the
  parser of what it writes.

  ## The script

  `script/0` is a constant POSIX `sh` script. Nothing a client sends is
  placed in it: the instance is named only by the exec request's path. It
  loops, every 2 s reading `/proc` directly (so it does not depend on `ps`,
  whose flags differ between procps and BusyBox) and writing one snapshot
  to stdout. It ends when its output is closed.

  ## Framing

  Each snapshot is `MACUS1 <length>\\n` followed by `<length>` bytes, the
  last of them a newline. A length above 1 MiB, a header that is not
  exactly that, or a body that does not parse is a malformed stream.

  The body is one record per line, tagged by its first character and a
  space:

    * `H <clock ticks per second> <page size> <the script's pid>`, first;
    * `S <line>`: the `cpu`, `cpuN` and `btime` lines of `/proc/stat`;
    * `M <line>`: the `MemTotal` and `MemAvailable` lines of `/proc/meminfo`;
    * `F <line>`: `/proc/net/fib_trie`, for local IPv4 addresses;
    * `I <line>`: `/proc/net/if_inet6`;
    * `P <fields>`: one process, its `stat` line, its working directory and
      then its arguments (at most 4 KiB of `cmdline`), separated by `\\x1f`,
      with newlines in them written as `\\x1e`;
    * `N <processes>`: the number of processes seen, last.

  At most 4,096 processes are listed; further ones are only counted. The
  script's own processes (its pid and descendants) and kernel threads
  (`PF_KTHREAD` in their `stat` flags) are left out. Names, arguments and
  directories that are not valid UTF-8 have the invalid bytes replaced with
  U+FFFD.
  """

  @max_bytes 1_048_576
  @max_processes 4_096
  @header_max 32
  @pf_kthread 0x00200000

  @script """
  exec 2>/dev/null
  LC_ALL=C
  export LC_ALL
  t=$(getconf CLK_TCK)
  case $t in (''|*[!0-9]*) t=100;; esac
  g=$(getconf PAGESIZE)
  case $g in (''|*[!0-9]*) g=4096;; esac
  while :; do
    s=$(
      printf 'H %s %s %s\\n' "$t" "$g" "$$"
      if [ -r /proc/stat ]; then
        while IFS= read -r l; do
          case $l in (cpu*|btime*) printf 'S %s\\n' "$l";; esac
        done < /proc/stat
      fi
      if [ -r /proc/meminfo ]; then
        while IFS= read -r l; do
          case $l in (MemTotal:*|MemAvailable:*) printf 'M %s\\n' "$l";; esac
        done < /proc/meminfo
      fi
      if [ -r /proc/net/fib_trie ]; then
        while IFS= read -r l; do printf 'F %s\\n' "$l"; done < /proc/net/fib_trie
      fi
      if [ -r /proc/net/if_inet6 ]; then
        while IFS= read -r l; do printf 'I %s\\n' "$l"; done < /proc/net/if_inet6
      fi
      n=0
      for d in /proc/[0-9]*; do
        IFS= read -r st < "$d/stat" || continue
        n=$((n + 1))
        [ "$n" -gt 4112 ] && continue
        w=
        cd -P "$d/cwd" && w=$PWD
        cd /
        printf 'P '
        { printf '%s\\000%s\\000' "$st" "$w"; head -c 4096 "$d/cmdline" || cat "$d/cmdline"; } |
          tr '\\000\\n' '\\037\\036'
        printf '\\n'
      done
      printf 'N %s\\n' "$n"
    )
    printf 'MACUS1 %s\\n%s\\n' "$((${#s} + 1))" "$s" || exit 0
    sleep 2
  done
  """

  @doc "The script, a constant."
  @spec script() :: String.t()
  def script, do: @script

  @doc "The largest snapshot accepted, in bytes."
  def max_bytes, do: @max_bytes

  @doc "The most processes listed in a snapshot."
  def max_processes, do: @max_processes

  @doc """
  Takes the complete snapshots from the front of `buffer`. Returns
  `{:ok, bodies, rest}`, or `{:error, :too_large | :malformed}`.
  """
  @spec frames(binary()) :: {:ok, [binary()], binary()} | {:error, :too_large | :malformed}
  def frames(buffer), do: frames(buffer, [])

  defp frames(buffer, acc) do
    case :binary.match(buffer, "\n") do
      :nomatch when byte_size(buffer) > @header_max ->
        {:error, :malformed}

      :nomatch ->
        {:ok, Enum.reverse(acc), buffer}

      {at, 1} when at > @header_max ->
        {:error, :malformed}

      {at, 1} ->
        <<header::binary-size(at), "\n", rest::binary>> = buffer

        with {:ok, length} <- header_length(header) do
          case rest do
            <<body::binary-size(length), rest::binary>> -> frames(rest, [body | acc])
            _ -> {:ok, Enum.reverse(acc), buffer}
          end
        end
    end
  end

  defp header_length("MACUS1 " <> digits) do
    case Integer.parse(digits) do
      {length, ""} when length > @max_bytes -> {:error, :too_large}
      {length, ""} when length > 0 -> {:ok, length}
      _ -> {:error, :malformed}
    end
  end

  defp header_length(_header), do: {:error, :malformed}

  @doc """
  Parses one snapshot body into its raw counters:
  `%{processes, process_count, addresses, cpus, cpu, booted_at, memory}`.
  `cpu` is `{busy_ticks, total_ticks}` or `nil`.
  """
  @spec parse(binary()) :: {:ok, map()} | {:error, :malformed}
  def parse(body) do
    with true <- String.ends_with?(body, "\n"),
         ["H " <> header | lines] <- String.split(binary_part(body, 0, byte_size(body) - 1), "\n"),
         {:ok, [ticks, page, self]} <- integers(header, 3),
         true <- ticks > 0 and page > 0,
         {"N " <> count, lines} <- List.pop_at(lines, -1),
         {count, ""} <- Integer.parse(count),
         {:ok, records} <- records(lines) do
      {:ok, build(records, ticks, page, self, count)}
    else
      _ -> {:error, :malformed}
    end
  end

  defp records(lines) do
    Enum.reduce_while(lines, {:ok, %{s: [], m: [], f: [], i: [], p: []}}, fn
      "S " <> line, {:ok, acc} -> {:cont, {:ok, %{acc | s: [line | acc.s]}}}
      "M " <> line, {:ok, acc} -> {:cont, {:ok, %{acc | m: [line | acc.m]}}}
      "F " <> line, {:ok, acc} -> {:cont, {:ok, %{acc | f: [line | acc.f]}}}
      "I " <> line, {:ok, acc} -> {:cont, {:ok, %{acc | i: [line | acc.i]}}}
      "P " <> line, {:ok, acc} -> {:cont, {:ok, %{acc | p: [line | acc.p]}}}
      _line, _acc -> {:halt, :error}
    end)
    |> case do
      {:ok, acc} -> {:ok, Map.new(acc, fn {k, v} -> {k, Enum.reverse(v)} end)}
      :error -> :error
    end
  end

  defp build(records, ticks, page, self, count) do
    {cpu, cpus, booted_at} = stat(records.s)
    seen = records.p |> Enum.map(&process(&1, ticks, page, booted_at)) |> Enum.reject(&is_nil/1)
    own = own(seen, self)

    processes =
      seen
      |> Enum.reject(&(MapSet.member?(own, &1["pid"]) or &1.kernel))
      |> Enum.sort_by(& &1["pid"])
      |> Enum.take(@max_processes)
      |> Enum.map(&Map.delete(&1, :kernel))

    hidden = Enum.count(seen, &(MapSet.member?(own, &1["pid"]) or &1.kernel))

    %{
      processes: processes,
      process_count: max(count - hidden, length(processes)),
      addresses: ipv4(records.f) ++ ipv6(records.i),
      cpus: cpus,
      cpu: cpu,
      booted_at: booted_at,
      memory: memory(records.m)
    }
  end

  # /proc/stat: the aggregate `cpu` line, the number of `cpuN` lines and
  # the boot time.
  defp stat(lines) do
    Enum.reduce(lines, {nil, 0, nil}, fn line, {cpu, cpus, booted_at} = acc ->
      case String.split(line) do
        ["cpu" | counters] ->
          {cpu_ticks(counters), cpus, booted_at}

        ["cpu" <> n | _] ->
          if digits?(n), do: {cpu, cpus + 1, booted_at}, else: acc

        ["btime", value] ->
          case Integer.parse(value) do
            {value, ""} -> {cpu, cpus, value}
            _ -> acc
          end

        _ ->
          acc
      end
    end)
  end

  # user nice system idle iowait irq softirq steal: busy is all but idle
  # and iowait.
  defp cpu_ticks(counters) do
    values = Enum.take(counters, 8)

    case integers(values, length(values)) do
      {:ok, values} when length(values) >= 4 ->
        idle = Enum.at(values, 3) + Enum.at(values, 4, 0)
        total = Enum.sum(values)
        {total - idle, total}

      _ ->
        nil
    end
  end

  defp memory(lines) do
    Map.new(lines, fn line ->
      case String.split(line) do
        ["MemTotal:", kb, "kB"] -> {"total", kilobytes(kb)}
        ["MemAvailable:", kb, "kB"] -> {"available", kilobytes(kb)}
        _ -> {nil, nil}
      end
    end)
    |> Map.delete(nil)
  end

  defp kilobytes(kb) do
    case Integer.parse(kb) do
      {kb, ""} -> kb * 1024
      _ -> nil
    end
  end

  # One `P` record: stat, cwd, then arguments. A record that does not parse
  # (a process that exited mid-read, a name with a newline) is skipped.
  defp process(line, ticks, page, booted_at) do
    with [stat, cwd | args] <- String.split(line, "\x1f"),
         [pid, rest] <- String.split(stat, " (", parts: 2),
         {pid, ""} <- Integer.parse(pid),
         [name, fields] <- split_last(rest, ") "),
         [state | _] = fields <- String.split(fields, " "),
         true <- length(fields) >= 22,
         {:ok, [ppid, flags, utime, stime, start, rss]} <-
           integers(Enum.map([1, 6, 11, 12, 19, 21], &Enum.at(fields, &1)), 6) do
      args = args |> drop_trailing_empty() |> Enum.map(&unescape/1)

      %{
        "pid" => pid,
        "ppid" => ppid,
        "name" => unescape(name),
        "state" => state,
        "args" => args,
        "cwd" => if(cwd == "", do: nil, else: unescape(cwd)),
        "started_at" => if(booted_at, do: booted_at + div(start, ticks)),
        "cpu_s" => Float.round((utime + stime) / ticks, 2),
        "rss" => rss * page,
        kernel: Bitwise.band(flags, @pf_kthread) != 0
      }
    else
      _ -> nil
    end
  end

  # `cmdline` ends with a NUL, so the last argument is followed by an empty
  # field; a truncated one is not.
  defp drop_trailing_empty(args) do
    case List.last(args) do
      "" -> Enum.drop(args, -1)
      _ -> args
    end
  end

  # Names, arguments and directories are bytes, and `cmdline` may be cut
  # inside a character: invalid UTF-8 becomes U+FFFD, so the snapshot always
  # encodes as JSON.
  defp unescape(text), do: text |> String.replace("\x1e", "\n") |> String.replace_invalid()

  defp split_last(text, separator) do
    case :binary.matches(text, separator) do
      [] ->
        []

      matches ->
        {at, len} = List.last(matches)
        [binary_part(text, 0, at), binary_part(text, at + len, byte_size(text) - at - len)]
    end
  end

  # The script's processes: its pid and everything descended from it.
  defp own(processes, self) do
    children = Enum.group_by(processes, & &1["ppid"], & &1["pid"])
    descend([self], children, MapSet.new())
  end

  defp descend([], _children, acc), do: acc

  defp descend([pid | rest], children, acc) do
    if MapSet.member?(acc, pid),
      do: descend(rest, children, acc),
      else: descend(Map.get(children, pid, []) ++ rest, children, MapSet.put(acc, pid))
  end

  # Kernel threads are marked PF_KTHREAD in their `stat` flags. A pid says
  # nothing: inside a container pid 2 is an ordinary process.

  # fib_trie lists each local address as `|-- A.B.C.D` followed by
  # `/32 host LOCAL`.
  defp ipv4(lines) do
    lines
    |> Enum.reduce({nil, []}, fn line, {last, acc} ->
      line = String.trim(line)

      cond do
        String.starts_with?(line, "|-- ") ->
          {String.trim_leading(line, "|-- "), acc}

        line == "/32 host LOCAL" and last != nil ->
          {last, [last | acc]}

        true ->
          {last, acc}
      end
    end)
    |> elem(1)
    |> Enum.flat_map(fn address ->
      case :inet.parse_ipv4strict_address(String.to_charlist(address)) do
        {:ok, {127, _, _, _}} -> []
        {:ok, ip} -> [ip]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&%{"family" => "inet", "address" => to_string(:inet.ntoa(&1))})
  end

  # if_inet6: address, interface index, prefix, scope, flags, name. Only
  # global addresses outside the loopback interface.
  defp ipv6(lines) do
    lines
    |> Enum.flat_map(fn line ->
      with [hex, _index, prefix, "00", _flags, interface] <- String.split(line),
           true <- interface != "lo",
           {:ok, ip} <- ipv6_address(hex),
           {prefix, ""} <- Integer.parse(prefix, 16) do
        [
          %{
            "family" => "inet6",
            "address" => to_string(:inet.ntoa(ip)),
            "prefix" => prefix,
            "interface" => interface
          }
        ]
      else
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1["interface"], &1["address"]})
  end

  defp ipv6_address(hex) when byte_size(hex) == 32 do
    case Base.decode16(hex, case: :mixed) do
      {:ok, <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>} ->
        {:ok, {a, b, c, d, e, f, g, h}}

      _ ->
        :error
    end
  end

  defp ipv6_address(_hex), do: :error

  defp integers(text, count) when is_binary(text), do: integers(String.split(text, " "), count)

  defp integers(values, count) when is_list(values) do
    parsed = Enum.map(values, &(is_binary(&1) && Integer.parse(&1)))

    if length(parsed) == count and Enum.all?(parsed, &match?({n, ""} when n >= 0, &1)),
      do: {:ok, Enum.map(parsed, &elem(&1, 0))},
      else: :error
  end

  defp digits?(text), do: text != "" and String.match?(text, ~r/\A[0-9]+\z/)
end
