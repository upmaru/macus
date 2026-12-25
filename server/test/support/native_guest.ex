defmodule Macus.TestSupport.NativeGuest do
  @moduledoc """
  One running native container in the `macus-containers` project of
  `Macus.TestSupport.IncusBackend`: its instance, an exec whose channels the
  test drives, and an SFTP server holding its log file, which `log/2` extends.
  """

  alias Opsmaru.Containers.Native.{Container, LogRecord}

  @project "macus-containers"
  @id String.duplicate("c1", 32)
  @log "/.opsmaru/logs/0000000001.log"
  @operation "native-exec"

  def id, do: @id
  def project, do: @project
  @doc "The Incus operation of the container's exec."
  def operation, do: @operation

  @doc "The world to keep in an Agent."
  def state do
    keys =
      Container.keys(%{
        id: @id,
        name: "native",
        created: ~U[2026-12-01 00:00:00Z],
        image_id: "sha256:" <> String.duplicate("ab", 32),
        image_ref: "busybox",
        labels: %{},
        config: %{},
        init: "fixture",
        autoremove: false
      })

    %{config: keys, log: LogRecord.magic(), exit: nil}
  end

  @doc "Writes one line to the container's log."
  def log(guest, line) do
    record = %LogRecord{
      stream: :stdout,
      run: 1,
      time: System.os_time(:nanosecond),
      data: line <> "\n"
    }

    bytes = record |> LogRecord.encode() |> IO.iodata_to_binary()
    Agent.update(guest, &%{&1 | log: &1.log <> bytes})
  end

  @doc """
  Ends the exec's operation as Incus does when its command exits with `code`.
  The test ends the output channels.
  """
  def exit(guest, code), do: Agent.update(guest, &%{&1 | exit: code})

  @doc "The answer to an Incus request, or `nil` for one this guest doesn't take."
  def request(guest, %{method: method, path: path, qs: qs, body: body}) do
    if URI.decode_query(qs)["project"] == @project,
      do: respond(method, path, body, guest)
  end

  defp respond("GET", "/1.0/instances", _, guest), do: {:sync, [instance(guest)]}

  defp respond("GET", "/1.0/operations/" <> @operation, _, guest) do
    case Agent.get(guest, & &1.exit) do
      nil ->
        {:sync, exec(%{})}

      code ->
        {:sync, %{exec(%{"return" => code}) | "status" => "Success", "status_code" => 200}}
    end
  end

  defp respond(method, "/1.0/instances/oc-" <> rest, body, guest) do
    case {method, String.split(rest, "/", parts: 2)} do
      {"GET", [_]} ->
        {:sync, 200, instance(guest), %{"etag" => ~s("native")}}

      {"PATCH", [_]} ->
        %{"config" => keys} = Jason.decode!(body)
        Agent.update(guest, &%{&1 | config: Map.merge(&1.config, keys)})
        {:sync, %{}}

      {"GET", [_, "state"]} ->
        {:sync, %{"status" => "Running"}}

      {"POST", [_, "exec"]} ->
        fds = %{"0" => "s0", "1" => "s1", "2" => "s2", "control" => "sc"}
        {:async, exec(%{"fds" => fds})}

      _ ->
        {:error, 404, "not found"}
    end
  end

  defp respond(_, _, _, _), do: nil

  defp instance(guest) do
    %{
      "name" => Container.instance_name(@id),
      "type" => "container",
      "status" => "Running",
      "config" => Agent.get(guest, & &1.config),
      "devices" => %{},
      "profiles" => ["default"]
    }
  end

  defp exec(metadata) do
    %{
      "id" => @operation,
      "class" => "websocket",
      "status" => "Running",
      "status_code" => 103,
      "resources" => %{},
      "metadata" => metadata,
      "err" => ""
    }
  end

  @doc """
  Takes over the connection of an SFTP upgrade: enough of SFTP v3 to list the
  log directory and read the log. Every other file is missing.
  """
  def takeover(_parent, _ref, socket, transport, _opts, buffer, guest) do
    :ok = transport.setopts(socket, active: false)
    sftp(socket, transport, buffer, guest)
    transport.close(socket)
    exit(:normal)
  end

  defp sftp(socket, transport, buffer, guest) do
    case buffer do
      <<size::32, packet::binary-size(size), rest::binary>> ->
        reply = answer(packet, guest)
        :ok = transport.send(socket, <<byte_size(reply)::32, reply::binary>>)
        sftp(socket, transport, rest, guest)

      _ ->
        case transport.recv(socket, 0, :infinity) do
          {:ok, bytes} -> sftp(socket, transport, buffer <> bytes, guest)
          {:error, _} -> :ok
        end
    end
  end

  # INIT
  defp answer(<<1, _::binary>>, _guest), do: <<2, 3::32>>
  # CLOSE
  defp answer(<<4, id::32, _::binary>>, _guest), do: status(id, 0)

  # OPEN
  defp answer(<<3, id::32, size::32, path::binary-size(size), _::binary>>, _guest),
    do: if(path == @log, do: handle(id, "log"), else: status(id, 2))

  # READ
  defp answer(<<5, id::32, 3::32, "log", offset::64, count::32>>, guest) do
    case Agent.get(guest, & &1.log) do
      <<_::binary-size(offset), bytes::binary>> when bytes != "" ->
        bytes = binary_part(bytes, 0, min(count, byte_size(bytes)))
        <<103, id::32, byte_size(bytes)::32, bytes::binary>>

      _ ->
        status(id, 1)
    end
  end

  # OPENDIR, then READDIR: the listing once, then its end.
  defp answer(<<11, id::32, _::binary>>, _guest) do
    Process.delete(:listed)
    handle(id, "dir")
  end

  defp answer(<<12, id::32, _::binary>>, guest) do
    if Process.put(:listed, true) do
      status(id, 1)
    else
      name = Path.basename(@log)
      size = byte_size(Agent.get(guest, & &1.log))
      entry = <<byte_size(name)::32, name::binary, 0::32, 1::32, size::64>>
      <<104, id::32, 1::32, entry::binary>>
    end
  end

  defp answer(<<_, id::32, _::binary>>, _guest), do: status(id, 2)

  defp handle(id, name), do: <<102, id::32, byte_size(name)::32, name::binary>>
  defp status(id, code), do: <<101, id::32, code::32, 0::32, 0::32>>
end
