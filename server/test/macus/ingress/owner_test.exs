defmodule Macus.Ingress.OwnerTest do
  use ExUnit.Case, async: false

  alias Macus.{Configuration, Ingress}
  alias Macus.Ingress.{Listener, Routes}

  @id String.duplicate("a", 64)
  @generation String.duplicate("b", 64)
  @host "app.macus.internal"

  test "after an upstream disappears, the Mac listener closes before waiting for Caddy" do
    directory =
      Path.join(System.tmp_dir!(), "macus-web-owner-#{System.unique_integer([:positive])}")

    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, config} = Configuration.new(directory)
    File.mkdir!(Configuration.gateway_dir(config))
    File.chmod!(Configuration.gateway_dir(config), 0o700)
    uid = File.lstat!(directory).uid

    route = %{host: @host, container_id: @id, port: 8080}
    assert :ok = Routes.save(config, uid, %{enabled: true, routes: [route]})
    inventory = start_supervised!({Agent, fn -> %{8080 => [%{container_id: @id}]} end})
    control = unix_listener(Path.join(directory, "ingress.sock"), 4)
    ports = unix_listener(Configuration.ports_socket(config), :raw)
    owner = self()
    worker = Task.async(fn -> guest(control, owner) end)
    worker_pid = worker.pid

    start_supervised!(
      {Macus.Ingress.Supervisor,
       state: config,
       uid: uid,
       listen_port: 0,
       inventory: fn -> {:ok, %{ports: Agent.get(inventory, & &1)}} end}
    )

    assert_receive :guest_apply, 2_000
    assert_eventually(fn -> %{state: :ready} = Ingress.status() end)
    assert %{state: :listening, port: port} = Listener.status(Listener)
    assert port > 0

    Agent.update(inventory, fn _ -> %{} end)
    send(Ingress, :refresh)
    assert_receive {:guest_stop, ^worker_pid}, 2_000
    assert %{state: :closed} = Listener.status(Listener)
    assert {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, port, [], 500)
    send(worker_pid, :stop_complete)
    assert_eventually(fn -> %{state: :inactive, missing: [@host]} = Ingress.status() end)

    :gen_tcp.close(control)
    :gen_tcp.close(ports)
    Task.await(worker)
  end

  defp unix_listener(path, packet) do
    {:ok, socket} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {:local, String.to_charlist(path)},
        packet: packet,
        active: false
      ])

    File.chmod!(path, 0o600)
    socket
  end

  defp guest(listener, owner) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        {:ok, bytes} = :gen_tcp.recv(socket, 0, 2_000)
        response = reply(Jason.decode!(bytes), owner)
        :ok = :gen_tcp.send(socket, Jason.encode!(response))
        :gen_tcp.close(socket)
        guest(listener, owner)

      {:error, :closed} ->
        :ok
    end
  end

  defp reply(%{"op" => "apply", "routes" => [%{"host" => @host, "port" => 8080}]}, owner) do
    send(owner, :guest_apply)
    %{ok: true, active: true, generation: @generation}
  end

  defp reply(%{"op" => "status"}, _owner), do: %{ok: true, active: true, generation: @generation}

  defp reply(%{"op" => "stop"}, owner) do
    send(owner, {:guest_stop, self()})

    receive do
      :stop_complete -> %{ok: true, active: false, generation: nil}
    after
      2_000 -> %{ok: false, error: "unavailable"}
    end
  end

  defp assert_eventually(assertion, attempts \\ 60)
  defp assert_eventually(assertion, 0), do: assertion.()

  defp assert_eventually(assertion, attempts) do
    assertion.()
  rescue
    MatchError ->
      Process.sleep(10)
      assert_eventually(assertion, attempts - 1)
  end
end
