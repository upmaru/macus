defmodule Macus.Docker.Peer do
  @moduledoc """
  Who a Docker request comes from: an enrolled gateway client certificate
  with the `docker` scope (`Macus.Proxy.Trust`).

  The peer is the certificate's fingerprint and DER, which the TLS handshake
  proved the client holds the key for, and nothing that can change while
  the certificate stays trusted. The same term is a request's `host_peer`
  on the raw path, its `conn.private[:opsmaru_containers_peer]` on the Plug
  path and the key its streams register under in the Docker relay registry
  (`Opsmaru.Containers.Docker.Relays`), so every stream of one certificate
  shares one key and `Macus.Docker.Revocation` ends them together.
  """

  alias Macus.Proxy.Trust

  @enforce_keys [:fingerprint, :certificate]
  defstruct [:fingerprint, :certificate]

  @type t :: %__MODULE__{fingerprint: String.t(), certificate: binary()}

  @doc """
  Resolves the presented DER certificate at `now`. `{:error, :forbidden}`
  for a certificate gateway trust holds without the `docker` scope, such as
  an Incus client, which Docker routes refuse with a Docker-shaped 403;
  `{:error, :unauthenticated}` for no certificate, or one that is not
  trusted, not exactly the stored one, or outside its validity period.
  """
  @spec resolve(Trust.store(), binary() | nil, DateTime.t()) ::
          {:ok, t()} | {:error, :forbidden | :unauthenticated}
  def resolve(store, der, now) when is_binary(der) do
    with {:ok, entry} <- Trust.lookup(store, der, now, "docker"),
         do: {:ok, %__MODULE__{fingerprint: entry["fingerprint"], certificate: der}}
  end

  def resolve(_store, _der, _now), do: {:error, :unauthenticated}

  @doc "Whether gateway trust still grants `peer` the `docker` scope at `now`."
  @spec valid?(Trust.store(), term(), DateTime.t()) :: boolean()
  def valid?(store, peer, now) do
    case Trust.snapshot(store) do
      {:ok, snapshot} -> valid_in?(snapshot, peer, now)
      {:error, _} -> false
    end
  end

  @doc "As `valid?/3`, against one `Macus.Proxy.Trust.snapshot/1` for many peers."
  @spec valid_in?(Trust.snapshot(), term(), DateTime.t()) :: boolean()
  def valid_in?(snapshot, %__MODULE__{fingerprint: fingerprint, certificate: der}, now) do
    match?(
      {:ok, %{"fingerprint" => ^fingerprint}},
      Trust.lookup_in(snapshot, der, now, "docker")
    )
  end

  def valid_in?(_snapshot, _peer, _now), do: false
end
