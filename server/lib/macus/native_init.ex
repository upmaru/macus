defmodule Macus.NativeInit do
  @moduledoc "The Linux ARM64 init shim bundled for native OCI containers."

  @relative_path "native_init/init-linux-arm64"
  @target "linux/arm64"

  @doc "The binary path relative to Macus's private application directory."
  def relative_path, do: @relative_path

  @doc "The guest target identified in the release manifest."
  def target, do: @target

  @doc "The SHA-256 accepted by the locked containers library for Linux ARM64."
  def sha256, do: Map.fetch!(Opsmaru.Containers.Native.Target.digests(), "aarch64")

  @doc "Where the runtime looks for the bundled binary. The target verifies its digest."
  @spec path() :: String.t() | nil
  def path do
    case :code.priv_dir(:macus) do
      dir when is_list(dir) -> Path.expand(@relative_path, List.to_string(dir))
      {:error, _} -> nil
    end
  end
end
