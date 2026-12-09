defmodule Macus.Ingress.ControlTest do
  use ExUnit.Case, async: true

  alias Macus.Configuration
  alias Macus.Ingress.Control

  test "the private control client uses one framed request and refuses a permissive socket" do
    directory =
      Path.join(System.tmp_dir!(), "macus-ingress-control-#{System.unique_integer([:positive])}")

    File.mkdir!(directory)
    File.chmod!(directory, 0o700)
    on_exit(fn -> File.rm_rf!(directory) end)
    {:ok, config} = Configuration.new(directory)
    path = Path.join(directory, "ingress.sock")
    uid = File.lstat!(directory).uid

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ip: {:local, String.to_charlist(path)},
        packet: 4,
        active: false
      ])

    File.chmod!(path, 0o644)
    assert {:error, :guest_unavailable} = Control.request(config, uid, %{op: "status"})

    File.chmod!(path, 0o600)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        {:ok, bytes} = :gen_tcp.recv(socket, 0, 2_000)
        assert Jason.decode!(bytes) == %{"op" => "status"}
        :ok = :gen_tcp.send(socket, ~s({"ok":true,"active":false,"generation":null}))
        :gen_tcp.close(socket)
      end)

    assert {:ok, %{"active" => false, "generation" => nil}} =
             Control.request(config, uid, %{op: "status"})

    Task.await(server)
    :gen_tcp.close(listener)
  end
end
