defmodule Macus.Access.Images.Catalog do
  @moduledoc """
  Reads the public catalog of the image server `images.linuxcontainers.org` and
  says which version an image has there now.

  The catalog is two JSON files over HTTPS: an index that names the second one, and
  the second one with each image. So this uses only Mint and no client of Incus. Only
  the commands of the owner about images call it (`Macus.Incus.Images`).

  The certificate has to be one that macOS trusts for this server's name. A redirect is
  an error, also one to the same server. One read has a limit for its size and for its
  time, and both count for the two files together.

  ## What counts

  Only what Incus can make a container from on ARM64. A version without that is passed
  over, for example while the server still adds files to it. The fingerprint is the one
  that Incus gives the same image (7.0.1, `shared/simplestreams`): the hash of its two
  files together, as the catalog has it. Incus checks it after the download.

  ## Configuration

  For tests, `config :macus, Macus.Access.Images.Catalog` or the options of `read/1` can
  have another `address`, `port`, `cacerts`, `timeout_ms` and `most_bytes`. The name of
  the server that the certificate has to have stays the same.
  """

  alias Mint.HTTP

  @host "images.linuxcontainers.org"
  @index "/streams/v1/index.json"
  @timeout_ms 30_000
  @most_bytes 33_554_432
  @arm64 ["arm64", "aarch64", "arm64_generic"]
  @sha256 ~r/\A[0-9a-f]{64}\z/
  @path ~r/\A[A-Za-z0-9_-][A-Za-z0-9._-]*(\/[A-Za-z0-9_-][A-Za-z0-9._-]*)*\z/
  # The file with the settings of an image, next to its disk.
  @meta "incus.tar.xz"

  @typedoc "`size` is what Incus downloads, in bytes."
  @type version :: %{
          fingerprint: String.t(),
          released_at: DateTime.t(),
          size: non_neg_integer()
        }

  @typedoc "By name, its newest version, or nil without a container for ARM64."
  @type t :: %{String.t() => version() | nil}

  @typedoc """
    * `:unreachable`: no connection, or it ended too early.
    * `:untrusted`: the certificate is not valid for this server.
    * `:redirected`: the server wants to send Macus somewhere else.
    * `:too_large`, `:too_slow`: a limit was reached.
    * `:no_catalog`: there is an answer, but not a catalog.
  """
  @type reason ::
          :unreachable | :untrusted | :redirected | :too_large | :too_slow | :no_catalog

  @doc "The name of the only server that this reads."
  @spec host() :: String.t()
  def host, do: @host

  @doc "The longest that `read/1` takes, in ms."
  @spec longest() :: pos_integer()
  def longest, do: @timeout_ms

  @doc "Connects to the server and reads the whole catalog."
  @spec read(keyword()) :: {:ok, t()} | {:error, reason()}
  def read(opts \\ []) do
    opts = Keyword.merge(Application.get_env(:macus, __MODULE__, []), opts)
    limit = now() + Keyword.get(opts, :timeout_ms, @timeout_ms)

    with {:ok, conn} <- connect(opts, limit),
         left = Keyword.get(opts, :most_bytes, @most_bytes),
         {:ok, body, conn, left} <- get(conn, @index, left, limit),
         {:ok, path} <- path(conn, body),
         {:ok, conn} <- again(conn, opts, limit),
         {:ok, body, conn, _left} <- get(conn, path, left, limit) do
      HTTP.close(conn)
      images(body)
    end
  end

  # The same connection, if the server keeps it open.
  defp again(conn, opts, limit) do
    if HTTP.open?(conn), do: {:ok, conn}, else: connect(opts, limit)
  end

  defp connect(opts, limit) do
    address = Keyword.get(opts, :address, @host)
    cacerts = Keyword.get_lazy(opts, :cacerts, &:public_key.cacerts_get/0)

    result =
      HTTP.connect(:https, address, Keyword.get(opts, :port, 443),
        hostname: @host,
        protocols: [:http1],
        mode: :passive,
        transport_opts: [
          verify: :verify_peer,
          cacerts: cacerts,
          timeout: left(limit),
          versions: [:"tlsv1.3", :"tlsv1.2"],
          log_level: :none
        ]
      )

    case result do
      {:ok, conn} -> {:ok, conn}
      {:error, error} -> {:error, reason(error)}
    end
  end

  defp get(conn, path, left, limit) do
    headers = [{"accept", "application/json"}, {"user-agent", "macus"}]

    case HTTP.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} -> receive_all(conn, ref, %{body: [], left: left}, limit)
      {:error, conn, error} -> ended(conn, reason(error))
    end
  end

  defp receive_all(conn, ref, got, limit) do
    with wait when wait > 0 <- left(limit),
         {:ok, conn, responses} <- HTTP.recv(conn, 0, wait) do
      case Enum.reduce_while(responses, got, &take(&1, &2, ref)) do
        {:error, reason} -> ended(conn, reason)
        {:done, got} -> {:ok, IO.iodata_to_binary(got.body), conn, got.left}
        got -> receive_all(conn, ref, got, limit)
      end
    else
      0 -> ended(conn, :too_slow)
      {:error, conn, error, _responses} -> ended(conn, reason(error))
    end
  end

  defp ended(conn, reason) do
    HTTP.close(conn)
    {:error, reason}
  end

  defp take({:status, ref, status}, got, ref) do
    case status do
      200 -> {:cont, got}
      _ when status in 300..399 -> {:halt, {:error, :redirected}}
      _ -> {:halt, {:error, :no_catalog}}
    end
  end

  defp take({:data, ref, data}, got, ref) do
    case got.left - byte_size(data) do
      left when left < 0 -> {:halt, {:error, :too_large}}
      left -> {:cont, %{got | body: [got.body, data], left: left}}
    end
  end

  defp take({:done, ref}, got, ref), do: {:halt, {:done, got}}
  defp take(_other, got, _ref), do: {:cont, got}

  defp reason(%{reason: :timeout}), do: :too_slow
  defp reason(%{reason: {:tls_alert, _alert}}), do: :untrusted
  defp reason(%Mint.HTTPError{}), do: :no_catalog
  defp reason(_error), do: :unreachable

  defp now, do: System.monotonic_time(:millisecond)
  defp left(limit), do: max(limit - now(), 0)

  # Where the index says that the images are. Only a file of the same server.
  defp path(conn, body) do
    with {:ok, %{"index" => %{} = index}} <- Jason.decode(body),
         path when is_binary(path) <- Enum.find_value(index, &images_path/1),
         true <- path =~ @path do
      {:ok, "/" <> path}
    else
      _ -> ended(conn, :no_catalog)
    end
  end

  defp images_path({_name, %{"datatype" => "image-downloads", "path" => path}}), do: path
  defp images_path(_entry), do: nil

  defp images(body) do
    case Jason.decode(body) do
      {:ok, %{"products" => %{} = products}} -> {:ok, Enum.reduce(products, %{}, &add/2)}
      _ -> {:error, :no_catalog}
    end
  end

  # Two products can have the same name, one for each architecture.
  defp add({_id, %{"aliases" => aliases, "versions" => %{} = versions} = product}, images)
       when is_binary(aliases) do
    newest = if product["arch"] in @arm64, do: newest(versions)

    for name <- String.split(aliases, ","),
        name = String.trim(name),
        name != "",
        reduce: images do
      images -> Map.update(images, name, newest, &later(&1, newest))
    end
  end

  defp add(_product, images), do: images

  defp later(nil, other), do: other
  defp later(one, nil), do: one
  defp later(one, other), do: Enum.max_by([one, other], & &1.released_at, DateTime)

  defp newest(versions) do
    versions
    |> Enum.filter(fn {serial, _} -> is_binary(serial) end)
    |> Enum.sort_by(&elem(&1, 0), :desc)
    |> Enum.find_value(&version/1)
  end

  defp version({serial, %{"items" => %{} = items}}) do
    with {:ok, at} <- released_at(serial),
         %{"size" => meta_size} = meta when is_integer(meta_size) <- item(items, @meta),
         {fingerprint, size} <- container(items, meta) do
      %{fingerprint: fingerprint, released_at: at, size: meta_size + size}
    else
      _ -> nil
    end
  end

  defp version(_version), do: nil

  # Incus prefers `squashfs` too. The disks of virtual machines have other types.
  defp container(items, meta) do
    squashfs = {meta["combined_squashfs_sha256"], item(items, "squashfs")}
    tar = {meta["combined_rootxz_sha256"] || meta["combined_sha256"], item(items, "root.tar.xz")}

    Enum.find_value([squashfs, tar], fn
      {fingerprint, %{"size" => size}} when is_binary(fingerprint) and is_integer(size) ->
        if fingerprint =~ @sha256, do: {fingerprint, size}

      _ ->
        nil
    end)
  end

  defp item(items, type) do
    Enum.find_value(items, fn {_name, item} -> match?(%{"ftype" => ^type}, item) && item end)
  end

  # `20261229_05:24` is a date with a time. Some servers give only the date.
  defp released_at(<<date::binary-size(8), rest::binary>>) do
    <<year::binary-size(4), month::binary-size(2), day::binary-size(2)>> = date

    time =
      case rest do
        <<"_", hour::binary-size(2), ":", minute::binary-size(2)>> -> "#{hour}:#{minute}:00"
        _ -> "00:00:00"
      end

    case DateTime.from_iso8601("#{year}-#{month}-#{day}T#{time}.000000Z") do
      {:ok, at, 0} -> {:ok, at}
      _ -> :error
    end
  end

  defp released_at(_serial), do: :error
end
