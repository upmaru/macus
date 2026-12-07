defmodule Macus.Live.Instance.SnapshotTest do
  # The fixed script and its parser. The two fixtures are real output of
  # the script in alpine:3.24 (BusyBox ash and applets) and debian:trixie
  # (dash and procps-era coreutils), each with a `sleep 30` started in
  # "/work dir".
  use ExUnit.Case, async: true

  alias Macus.Live.Instance
  alias Macus.Live.Instance.Snapshot

  @fixtures Path.expand("../../../fixtures/live", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, "snapshot_#{name}.txt"))

  defp body(lines), do: Enum.join(lines, "\n") <> "\n"
  defp frame(body), do: "MACUS1 #{byte_size(body)}\n" <> body

  defp stat(pid, ppid, name, opts \\ []) do
    utime = Keyword.get(opts, :utime, 150)
    stime = Keyword.get(opts, :stime, 50)
    start = Keyword.get(opts, :start, 1_000)
    rss = Keyword.get(opts, :rss, 256)
    flags = Keyword.get(opts, :flags, 4_194_560)

    "#{pid} (#{name}) S #{ppid} #{pid} #{pid} 0 -1 #{flags} 100 0 0 0 #{utime} #{stime} 0 0 20 0 1 0 #{start} 1000000 #{rss} 18446744073709551615"
  end

  defp process(stat, cwd, args), do: "P " <> Enum.join([stat, cwd | args], "\x1f")

  defp minimal(processes, count \\ nil) do
    body(
      [
        "H 100 4096 900",
        "S cpu  100 0 50 800 50 0 0 0 0 0",
        "S cpu0 1 0 1 1",
        "S btime 1700000000"
      ] ++
        processes ++ ["N #{count || length(processes)}"]
    )
  end

  describe "the script" do
    test "is a constant with nothing interpolated, and the exec carries it unchanged" do
      script = Snapshot.script()
      assert script == Snapshot.script()
      refute script =~ "\#{"
      assert Instance.exec_body()["command"] == ["sh", "-c", script]
      assert Instance.exec_body()["interactive"] == false

      # The project and name are not in the request body at all.
      body = :erlang.term_to_binary(Instance.exec_body())
      refute body =~ "macus-containers"
    end

    test "reads /proc directly and depends on no ps" do
      script = Snapshot.script()
      refute script =~ ~r/\bps\b/
      assert script =~ "/proc/[0-9]*"
      assert script =~ "MACUS1"
    end
  end

  describe "procps and BusyBox shaped output" do
    for name <- ["busybox", "dash_procps"] do
      test "#{name}: parses, leaving out the script's own processes" do
        {:ok, [body], ""} = Snapshot.frames(fixture(unquote(name)))
        {:ok, raw} = Snapshot.parse(body)

        assert Enum.map(raw.processes, & &1["name"]) == ["docker-init", "sh", "sleep", "timeout"]
        assert raw.process_count == 4

        sleep = Enum.find(raw.processes, &(&1["name"] == "sleep"))
        assert sleep["args"] == ["sleep", "30"]
        assert sleep["cwd"] == "/work dir"
        assert sleep["state"] == "S"
        assert is_integer(sleep["started_at"]) and sleep["started_at"] >= raw.booted_at
        assert is_float(sleep["cpu_s"])
        assert sleep["rss"] > 0 and rem(sleep["rss"], 4096) == 0

        shell = Enum.find(raw.processes, &(&1["name"] == "sh"))
        assert ["sh", "-c", command] = shell["args"]
        assert command =~ ~s(mkdir -p "/work dir")

        assert raw.addresses == [%{"family" => "inet", "address" => "192.168.215.2"}]
        assert raw.cpus > 0
        assert {busy, total} = raw.cpu
        assert busy < total
        assert raw.memory["total"] > raw.memory["available"]
      end
    end
  end

  describe "frames/1" do
    test "takes complete snapshots and keeps a partial one" do
      one = frame(minimal([]))
      two = frame(minimal([process(stat(10, 1, "app"), "/", ["app"])]))
      half = binary_part(two, 0, div(byte_size(two), 2))

      assert {:ok, [_, _], ""} = Snapshot.frames(one <> two)
      assert {:ok, [_], ^half} = Snapshot.frames(one <> half)
      assert {:ok, [], "MACUS1 12"} = Snapshot.frames("MACUS1 12")
    end

    test "refuses a malformed header and a snapshot over 1 MiB" do
      assert {:error, :malformed} = Snapshot.frames("HELLO 12\n")
      assert {:error, :malformed} = Snapshot.frames("MACUS1 x\n")
      assert {:error, :malformed} = Snapshot.frames("MACUS1 0\n")
      assert {:error, :malformed} = Snapshot.frames("MACUS1 -5\n")
      assert {:error, :malformed} = Snapshot.frames(String.duplicate("x", 40))
      assert {:error, :too_large} = Snapshot.frames("MACUS1 #{1_048_577}\n")
      assert {:ok, [], _} = Snapshot.frames("MACUS1 #{1_048_576}\n")
    end
  end

  describe "parse/1" do
    test "a process: name with spaces and parentheses, arguments, working directory and times" do
      line =
        process(
          stat(42, 1, "my (odd) name", utime: 250, stime: 50, start: 500, rss: 10),
          "/srv/a\x1eb",
          [
            "node",
            "--flag",
            "two\x1elines",
            ""
          ]
        )

      {:ok, raw} = Snapshot.parse(minimal([line]))

      assert [
               %{
                 "pid" => 42,
                 "ppid" => 1,
                 "name" => "my (odd) name",
                 "state" => "S",
                 "args" => ["node", "--flag", "two\nlines"],
                 "cwd" => "/srv/a\nb",
                 "started_at" => 1_700_000_005,
                 "cpu_s" => 3.0,
                 "rss" => 40_960
               }
             ] = raw.processes
    end

    test "a truncated command line keeps its last argument; no working directory is nil" do
      {:ok, raw} =
        Snapshot.parse(minimal([process(stat(7, 1, "java"), "", ["java", "-cp", "a:b:c"])]))

      assert [%{"args" => ["java", "-cp", "a:b:c"], "cwd" => nil}] = raw.processes

      {:ok, raw} = Snapshot.parse(minimal([process(stat(8, 1, "zombie"), "", [""])]))
      assert [%{"args" => []}] = raw.processes
    end

    test "leaves out the script's descendants and kernel threads, and counts the rest" do
      # PF_KTHREAD (0x00200000) marks a kernel thread, whatever its pid.
      kthread = 0x00208040

      processes = [
        process(stat(1, 0, "init"), "/", ["init"]),
        process(stat(2, 0, "kthreadd", flags: kthread), "", [""]),
        process(stat(3, 2, "rcu_gp", flags: kthread), "", [""]),
        process(stat(900, 1, "sh"), "/", ["sh", "-c", "script"]),
        process(stat(901, 900, "sh"), "/", ["sh", "-c", "script"]),
        process(stat(902, 901, "tr"), "/", ["tr"]),
        process(stat(50, 1, "agent"), "/home", ["claude"])
      ]

      {:ok, raw} = Snapshot.parse(minimal(processes, 9))
      assert Enum.map(raw.processes, & &1["pid"]) == [1, 50]
      refute Enum.any?(raw.processes, &Map.has_key?(&1, :kernel))
      # Two more were seen than listed (beyond the script's limit).
      assert raw.process_count == 4
    end

    test "in a container pid 2 is an ordinary process, kept with its children" do
      processes = [
        process(stat(1, 0, "tini"), "/", ["tini"]),
        process(stat(2, 1, "supervisor"), "/srv", ["supervisor"]),
        process(stat(3, 2, "worker"), "/srv", ["worker"])
      ]

      {:ok, raw} = Snapshot.parse(minimal(processes))
      assert Enum.map(raw.processes, & &1["name"]) == ["tini", "supervisor", "worker"]
      assert raw.process_count == 3
    end

    test "text that is not valid UTF-8, or cut inside a character, still encodes as JSON" do
      # "café" cut after the first byte of "é", a Latin-1 byte in a
      # directory and in a name.
      cut = binary_part("café", 0, 4)

      processes = [
        process(stat(10, 1, <<"n", 0xE9>>), <<"/srv/", 0xFF, "x">>, ["python", cut])
      ]

      {:ok, raw} = Snapshot.parse(minimal(processes))
      assert [process] = raw.processes
      assert process["args"] == ["python", "caf\uFFFD"]
      assert process["cwd"] == "/srv/\uFFFDx"
      assert process["name"] == "n\uFFFD"
      assert {:ok, _} = Jason.encode(raw.processes)
    end

    test "lists at most 4,096 processes, by pid, and counts all of them" do
      processes = for pid <- 6_000..1_000//-1, do: process(stat(pid, 1, "p"), "/", ["p"])
      {:ok, raw} = Snapshot.parse(minimal(processes, 5_100))

      assert length(raw.processes) == 4_096
      assert hd(raw.processes)["pid"] == 1_000
      assert raw.process_count == 5_100
    end

    test "skips a process record that does not parse" do
      processes = [
        process(stat(10, 1, "ok"), "/", ["ok"]),
        "P 11 (cut",
        process("12 (short) S 1 2 3", "/", ["x"])
      ]

      {:ok, raw} = Snapshot.parse(minimal(processes))
      assert Enum.map(raw.processes, & &1["pid"]) == [10]
    end

    test "CPU, memory and addresses" do
      body =
        body([
          "H 100 4096 900",
          "S cpu  100 5 50 800 45 0 0 0 0 0",
          "S cpu0 1 0 1 1",
          "S cpu1 1 0 1 1",
          "S btime 1700000000",
          "M MemTotal:        2048 kB",
          "M MemAvailable:    1024 kB",
          "F Main:",
          "F   +-- 0.0.0.0/0 3 0 5",
          "F      |-- 10.0.0.5",
          "F         /32 host LOCAL",
          "F      |-- 127.0.0.1",
          "F         /32 host LOCAL",
          "F      |-- 10.0.0.255",
          "F         /32 link BROADCAST",
          "F Local:",
          "F      |-- 10.0.0.5",
          "F         /32 host LOCAL",
          "I fd4200000000000000000000000000a1 02 40 00 00 eth0",
          "I fe800000000000000216 3efffe000001 02 40 20 80 eth0",
          "I 00000000000000000000000000000001 01 80 10 80 lo",
          "N 0"
        ])

      {:ok, raw} = Snapshot.parse(body)
      assert raw.cpu == {155, 1000}
      assert raw.cpus == 2
      assert raw.booted_at == 1_700_000_000
      assert raw.memory == %{"total" => 2_097_152, "available" => 1_048_576}

      assert raw.addresses == [
               %{"family" => "inet", "address" => "10.0.0.5"},
               %{
                 "family" => "inet6",
                 "address" => "fd42::a1",
                 "prefix" => 64,
                 "interface" => "eth0"
               }
             ]
    end

    test "refuses a malformed body" do
      for body <- [
            "",
            "no newline",
            body(["S cpu 1 2 3 4", "N 0"]),
            body(["H 100 4096", "N 0"]),
            body(["H 0 4096 1", "N 0"]),
            body(["H 100 4096 1"]),
            body(["H 100 4096 1", "N x"]),
            body(["H 100 4096 1", "Q what", "N 0"]),
            body(["H 100 4096 1", "N 0", "S cpu 1 2 3 4"])
          ] do
        assert Snapshot.parse(body) == {:error, :malformed}, inspect(body)
      end
    end
  end

  describe "topic keys" do
    test "name a project and an instance" do
      assert Instance.key("instance:default:c1") == {:ok, {"default", "c1"}}

      assert Instance.key("instance:macus-containers:docker-engine") ==
               {:ok, {"macus-containers", "docker-engine"}}

      # The instance name is after the last colon.
      assert Instance.key("instance:a:b:c1") == {:ok, {"a:b", "c1"}}
    end

    test "refuse empty, long, slashed and non-printable names" do
      for topic <- [
            "instance:",
            "instance:default",
            "instance::c1",
            "instance:default:",
            "instance:default:a/b",
            "instance:de/fault:c1",
            "instance:default:c 1",
            "instance:default:c1\n",
            "instance:default:" <> String.duplicate("a", 256),
            "instances",
            "other:default:c1"
          ] do
        assert Instance.key(topic) == :error, inspect(topic)
      end
    end
  end
end
