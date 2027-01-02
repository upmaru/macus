defmodule Macus.TestSupport.ImageServer do
  @moduledoc """
  A scripted image server on this Mac, with a certificate made in the test. It has a
  catalog in the format of `images.linuxcontainers.org` and no images. Nothing here
  connects to a real server.
  """

  alias Macus.TestSupport.{HTTPFixture, TLSIdentity}

  @host "images.linuxcontainers.org"

  @doc """
  Starts it with `products` (`product/3`). Returns `opts`, with which
  `Macus.Access.Images.Catalog.read/1` reaches it. `hostname` is the name in its
  certificate.
  """
  def start!(root, products \\ [], hostname \\ @host) do
    {:ok, products} = Agent.start_link(fn -> %{products: products, answer: nil} end)
    name = "images-#{System.unique_integer([:positive])}"
    identity = TLSIdentity.generate(root, name, hostname)

    {:ok, fixture} =
      HTTPFixture.start_link(
        transport: :ssl,
        certfile: identity.certfile,
        keyfile: identity.keyfile,
        handler: &answer(products, &1)
      )

    %{url: "https://localhost:" <> port} = HTTPFixture.endpoint(fixture)
    opts = [address: "localhost", port: String.to_integer(port), cacerts: [identity.ca_der]]
    %{fixture: fixture, products: products, opts: opts}
  end

  @doc "What was asked, as paths."
  def asked(server), do: server.fixture |> HTTPFixture.requests() |> Enum.map(& &1.target)

  @doc "Replaces the products, so a version can come or go."
  def publish!(server, products),
    do: Agent.update(server.products, &%{&1 | products: products})

  @doc "Answers each request for `path` with `response` from now on."
  def answer!(server, path, response),
    do: Agent.update(server.products, &%{&1 | answer: {path, response}})

  @doc """
  One product. `versions` has by serial a letter, which 64 times is the fingerprint of
  the container, or its items.
  """
  def product(aliases, versions, arch \\ "arm64") do
    versions =
      Map.new(versions, fn {serial, version} ->
        {serial, %{"items" => if(is_binary(version), do: container(version), else: version)}}
      end)

    {"#{aliases}:#{arch}", %{"aliases" => aliases, "arch" => arch, "versions" => versions}}
  end

  @doc "The files of a container and of a virtual machine, as the real server has both."
  def container(letter) do
    meta = %{
      "ftype" => "incus.tar.xz",
      "size" => 1_000,
      "combined_squashfs_sha256" => String.duplicate(letter, 64),
      "combined_disk-kvm-img_sha256" => String.duplicate("0", 64)
    }

    machine(%{"incus.tar.xz" => meta, "rootfs.squashfs" => file("squashfs", 100_000_000)})
  end

  @doc "The same without a container."
  def machine(items \\ %{}) do
    meta = %{
      "ftype" => "incus.tar.xz",
      "size" => 1_000,
      "combined_disk-kvm-img_sha256" => String.duplicate("0", 64)
    }

    Map.merge(
      %{"incus.tar.xz" => meta, "disk.qcow2" => file("disk-kvm.img", 300_000_000)},
      items
    )
  end

  defp file(type, size), do: %{"ftype" => type, "size" => size}

  defp answer(agent, %{method: "GET", target: target}) do
    %{products: products, answer: answer} = Agent.get(agent, & &1)

    case {answer, target} do
      {{^target, response}, _} -> response
      {_, "/streams/v1/index.json"} -> %{status: 200, body: index()}
      {_, "/streams/v1/images.json"} -> %{status: 200, body: %{"products" => Map.new(products)}}
      _ -> %{status: 404, body: %{}}
    end
  end

  def index(path \\ "streams/v1/images.json") do
    %{
      "format" => "index:1.0",
      "index" => %{"images" => %{"datatype" => "image-downloads", "path" => path}}
    }
  end
end
