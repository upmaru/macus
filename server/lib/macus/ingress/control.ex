defmodule Macus.Ingress.Control do
  @moduledoc false

  alias Macus.{Configuration, PrivatePath}
  alias Macus.Ingress.Routes

  @timeout 12_000

  def request(%Configuration{state_dir: state}, uid, message) do
    path = Path.join(state, "ingress.sock")
    deadline = System.monotonic_time(:millisecond) + @timeout

    with :ok <- PrivatePath.private_dir(state, uid),
         :ok <- PrivatePath.private_entry(path, uid, :socket),
         {:ok, bytes} <- Jason.encode(message),
         true <- byte_size(bytes) in 1..Routes.limit(),
         {:ok, socket} <-
           :gen_tcp.connect(
             {:local, String.to_charlist(path)},
             0,
             [:binary, active: false, packet: 4, packet_size: Routes.limit()],
             remaining(deadline)
           ) do
      try do
        with :ok <-
               :inet.setopts(socket, send_timeout: remaining(deadline), send_timeout_close: true),
             :ok <- :gen_tcp.send(socket, bytes),
             {:ok, answer} <- :gen_tcp.recv(socket, 0, remaining(deadline)),
             {:ok, %{} = decoded} <- Jason.decode(answer) do
          decode(decoded)
        else
          _ -> {:error, :guest_unavailable}
        end
      after
        :gen_tcp.close(socket)
      end
    else
      _ -> {:error, :guest_unavailable}
    end
  end

  defp decode(%{"ok" => true} = reply), do: {:ok, Map.delete(reply, "ok")}
  defp decode(%{"ok" => false, "error" => "conflict"}), do: {:error, :guest_port_in_use}
  defp decode(_), do: {:error, :guest_unavailable}

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
