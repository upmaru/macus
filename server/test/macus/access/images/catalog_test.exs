defmodule Macus.Access.Images.CatalogTest do
  use ExUnit.Case, async: true

  alias Macus.Access.Images.Catalog
  alias Macus.TestSupport.ImageServer

  import ImageServer, only: [container: 1, machine: 0, product: 2, product: 3]

  @index "/streams/v1/index.json"
  @images "/streams/v1/images.json"

  setup do
    root = Path.join(System.tmp_dir!(), "mcat-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  defp server(ctx, products \\ [product("debian/13", %{"20261229_05:24" => "a"})]),
    do: ImageServer.start!(ctx.root, products)

  defp print(letter), do: String.duplicate(letter, 64)

  test "finds the newest container for ARM64 by each name of an image", ctx do
    server =
      server(ctx, [
        product("debian/13,debian/trixie", %{"20261229_05:24" => "a", "20261228_05:24" => "b"}),
        product("debian/13,debian/trixie", %{"20270101_05:24" => "c"}, "amd64"),
        product("alpine/3.23", %{"20261230" => "d"}),
        # The server has not finished this one yet.
        product("fedora/43", %{"20261231_20:33" => machine(), "20261230_20:33" => "e"})
      ])

    assert {:ok, catalog} = Catalog.read(server.opts)

    debian = %{
      fingerprint: print("a"),
      released_at: ~U[2026-12-29 05:24:00.000000Z],
      size: 100_001_000
    }

    assert catalog["debian/13"] == debian
    assert catalog["debian/trixie"] == debian
    assert catalog["alpine/3.23"].released_at == ~U[2026-12-30 00:00:00.000000Z]
    assert catalog["fedora/43"].fingerprint == print("e")
    assert ImageServer.asked(server) == [@index, @images]
  end

  test "tells a name without a container for ARM64 from one that is not there", ctx do
    server =
      server(ctx, [
        product("windows/11", %{"20261229_05:24" => machine()}),
        product("old/1", %{"20261229_05:24" => "a"}, "armhf"),
        product("broken/1", %{"20261229_05:24" => put_in(container("x"), ["disk.qcow2"], 1)}),
        product("date/1", %{"20261399" => "a"})
      ])

    assert {:ok, catalog} = Catalog.read(server.opts)
    assert catalog == %{"windows/11" => nil, "old/1" => nil, "broken/1" => nil, "date/1" => nil}
  end

  test "takes the archive of an image without squashfs", ctx do
    items = %{
      "incus.tar.xz" => %{
        "ftype" => "incus.tar.xz",
        "size" => 5,
        "combined_rootxz_sha256" => print("c")
      },
      "root.tar.xz" => %{"ftype" => "root.tar.xz", "size" => 7}
    }

    server = server(ctx, [product("debian/13", %{"20261229_05:24" => items})])
    assert {:ok, %{"debian/13" => %{size: 12} = version}} = Catalog.read(server.opts)
    assert version.fingerprint == print("c")
  end

  describe "does not believe" do
    test "a certificate of an authority that it does not trust", ctx do
      server = server(ctx)
      other = ImageServer.start!(ctx.root)
      opts = Keyword.put(server.opts, :cacerts, other.opts[:cacerts])
      assert Catalog.read(opts) == {:error, :untrusted}
      assert ImageServer.asked(server) == []
    end

    test "a certificate for another name", ctx do
      server = ImageServer.start!(ctx.root, [], "localhost")
      assert Catalog.read(server.opts) == {:error, :untrusted}
      assert ImageServer.asked(server) == []
    end

    test "a redirect, to another server or the same one", ctx do
      server = server(ctx)
      other = server(ctx)

      for path <- [@index, @images],
          to <- ["https://localhost:#{other.opts[:port]}#{path}", "/streams/v2/index.json"],
          status <- [301, 302, 307, 308] do
        ImageServer.answer!(server, path, %{
          status: status,
          body: %{},
          headers: %{"Location" => to}
        })

        assert Catalog.read(server.opts) == {:error, :redirected}
      end

      assert ImageServer.asked(other) == []
      assert Enum.uniq(ImageServer.asked(server)) == [@index, @images]
    end

    test "an index that names a file of another server or outside of its folder", ctx do
      server = server(ctx)

      for path <- ["https://localhost/x.json", "//localhost/x.json", "../x.json", "a/../x", "", 5] do
        ImageServer.answer!(server, @index, %{status: 200, body: ImageServer.index(path)})
        assert Catalog.read(server.opts) == {:error, :no_catalog}
      end

      assert Enum.uniq(ImageServer.asked(server)) == [@index]
    end

    test "an answer that is no catalog", ctx do
      server = server(ctx)
      page = "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n<html>"

      for path <- [@index, @images],
          answer <- [
            %{raw: page},
            %{raw: "no HTTP at all"},
            %{status: 200, body: []},
            %{status: 200, body: %{"index" => [], "products" => []}},
            %{status: 404, body: %{}},
            %{status: 503, body: %{}}
          ] do
        ImageServer.answer!(server, path, answer)
        assert {path, Catalog.read(server.opts)} == {path, {:error, :no_catalog}}
      end
    end
  end

  test "no connection stays open after any answer, also if the server keeps it", ctx do
    server = server(ctx)
    json = &%{wire_chunks: [{0, http("200 OK", Jason.encode!(&1))}, {60_000, ""}]}
    gone = %{wire_chunks: [{0, http("404 Not Found", "{}")}, {60_000, ""}]}
    page = %{wire_chunks: [{0, http("200 OK", "<html>")}, {60_000, ""}]}

    for path <- [@index, @images], answer <- [json.(%{}), json.([]), page, gone] do
      ImageServer.answer!(server, path, answer)
      assert Catalog.read(server.opts) == {:error, :no_catalog}
      assert {path, answer, connections(server)} == {path, answer, 0}
    end

    ImageServer.answer!(server, @images, json.(%{"products" => %{}}))
    assert Catalog.read(server.opts) == {:ok, %{}}
    assert connections(server) == 0
  end

  defp http(status, body),
    do: "HTTP/1.1 #{status}\r\nContent-Length: #{byte_size(body)}\r\n\r\n#{body}"

  # The sockets of this Erlang node that are connected to the scripted server.
  defp connections(server) do
    peer = {:ok, {{127, 0, 0, 1}, server.opts[:port]}}

    Enum.count(Port.list(), fn port ->
      Port.info(port, :name) == {:name, ~c"tcp_inet"} and :inet.peername(port) == peer
    end)
  end

  test "the limit for the size counts for both files, also without a length", ctx do
    server = server(ctx)
    {:ok, _} = Catalog.read(server.opts)
    index = byte_size(Jason.encode!(ImageServer.index()))
    assert Catalog.read([most_bytes: index - 1] ++ server.opts) == {:error, :too_large}
    assert Catalog.read([most_bytes: index + 10] ++ server.opts) == {:error, :too_large}

    endless = for _ <- 1..1_000, do: {0, "1000\r\n" <> String.duplicate("x", 4096) <> "\r\n"}
    head = {0, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"}
    ImageServer.answer!(server, @images, %{wire_chunks: [head | endless]})
    assert Catalog.read([most_bytes: 100_000] ++ server.opts) == {:error, :too_large}
  end

  test "the limit for the time counts for the whole read", ctx do
    server = server(ctx)
    # Each part comes in time by itself.
    head = {0, "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n"}
    slow = for _ <- 1..1_000, do: {100, "x"}
    ImageServer.answer!(server, @images, %{wire_chunks: [head | slow]})
    assert Catalog.read([timeout_ms: 2_000] ++ server.opts) == {:error, :too_slow}
  end

  test "a server that is not there or hangs up", ctx do
    server = server(ctx)
    ImageServer.answer!(server, @images, %{raw: ""})
    assert Catalog.read(server.opts) == {:error, :unreachable}
    GenServer.stop(server.fixture)
    assert Catalog.read(server.opts) == {:error, :unreachable}
  end

  test "no test can reach the real server without saying so" do
    assert Catalog.read() == {:error, :unreachable}
  end

  # Stage 3 of route-workloads-through-exos takes the library out of the server.
  test "the reader uses nothing of opsmaru_incus" do
    {:ok, {_, [imports: imports]}} = :beam_lib.chunks(:code.which(Catalog), [:imports])
    modules = imports |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    refute Enum.any?(modules, &String.contains?(inspect(&1), "Incus"))
    # And of Macus itself nothing that could bring it in.
    refute Enum.any?(modules, &String.starts_with?(inspect(&1), "Macus"))
  end
end
