defmodule Macus.ExOS.ClientTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Macus.Configuration
  alias Macus.ExOS.{Client, Error, Key, Signer}
  alias Macus.ExOS.Client.Response
  alias Macus.TestSupport.ExOSRouter

  @owner %{principal: "owner", scopes: ["incus.native", "docker.engine"]}
  @inline_limit 4_194_304

  setup do
    root = Path.join(System.tmp_dir!(), "mxc-#{System.unique_integer([:positive])}")
    server = Path.join(root, "server")
    File.mkdir_p!(server)
    for dir <- [root, server], do: File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, state} = Configuration.new(root)
    uid = File.lstat!(root).uid
    {:ok, key} = Key.create(state, uid)
    client = client(state, uid, key, streamed_bodies: true)
    %{state: state, uid: uid, key: key, client: client, path: Configuration.exos_socket(state)}
  end

  describe "a signed request" do
    test "carries one assertion for the caller and none of the client's own claims", ctx do
      router = router(ctx)

      headers = [
        {"Exos-Assertion", "v1.forged.forged"},
        {"exos-principal", "root"},
        {"EXOS-Body-Signature", "forged"},
        {"Authorization", "Bearer secret"},
        {"Cookie", "secret"},
        {"Connection", "keep-alive, X-Incus-Mode"},
        {"X-Incus-Mode", "0777"},
        {"X-Forwarded-Host", "elsewhere"},
        {"Content-Length", "999"},
        {"If-Match", "\"etag\""},
        {"Content-Type", "application/json"}
      ]

      caller =
        Map.merge(@owner, %{
          tls_client_sha256: String.duplicate("a", 64),
          api_version: "1",
          generation: 7
        })

      request = %{
        api: :incus,
        method: "PUT",
        path: "/1.0/instances/web?project=a%20b",
        headers: headers,
        body: "{}"
      }

      assert {:ok, %Response{status: 200, body: "ok"}} =
               Client.request(ctx.client, caller, request)

      assert [sent] = ExOSRouter.requests(router)
      names = for {name, _} <- sent.headers, do: name
      assert [_] = Enum.filter(names, &String.starts_with?(&1, "exos-"))

      assert Enum.sort(names -- ["user-agent"]) ==
               ~w(content-length content-type exos-assertion host if-match)

      refute sent.raw =~ "forged"
      refute sent.raw =~ "secret"

      claims = claims(sent)
      assert claims["principal"] == "owner"
      assert claims["scopes"] == ["docker.engine", "incus.native"]
      assert claims["path"] == "/1.0/instances/web?project=a%20b"
      assert claims["tls_client_sha256"] == String.duplicate("a", 64)
      assert {claims["api_version"], claims["generation"]} == {"1", 7}
      assert {claims["gateway"], claims["audience"], claims["target"]} == {"macus", "vz", "vz-1"}
      assert claims["key_id"] == ctx.key.id
    end

    test "names the API's canonical host whatever host the client used", ctx do
      router = router(ctx)

      for {api, path, expected} <- [
            {:incus, "/1.0/instances", "incus.macus.internal"},
            {:docker, "/containers/json", "docker.macus.internal"},
            {:core, "/catalog", "macus.internal"}
          ],
          used <- ["127.0.0.1:8443", "docker", "incus.macus.internal", "evil.example"] do
        request = %{api: api, method: "GET", path: path, headers: [{"Host", used}]}
        assert {:ok, %Response{status: 200}} = Client.request(ctx.client, @owner, request)
        sent = router |> ExOSRouter.requests() |> List.last()
        assert sent.host == expected
        assert claims(sent)["host"] == expected
      end
    end

    test "carries an assertion of 20,480 bytes whole, and a longer one is not sent", ctx do
      router = router(ctx)
      request = %{api: :core, method: "GET", path: "/catalog"}
      send = &Client.request(ctx.client, %{@owner | scopes: [String.duplicate("x", &1)]}, request)

      assert {:ok, %Response{status: 200}} = send.(1)

      [_, payload] =
        Regex.run(~r/exos-assertion: v1\.([^.]+)\./, hd(ExOSRouter.requests(router)).raw)

      # A payload of 12,048 bytes fills the value.
      longest = 12_049 - byte_size(Base.url_decode64!(payload, padding: false))

      assert {:ok, %Response{status: 200}} = send.(longest)
      sent = router |> ExOSRouter.requests() |> List.last()
      assert {"exos-assertion", value} = List.keyfind(sent.headers, "exos-assertion", 0)
      assert byte_size(value) == 20_480

      assert send.(longest + 1) ==
               {:error, %Error{code: :invalid_request, outcome: :not_sent}}

      assert length(Enum.reject(ExOSRouter.requests(router), &(&1 == :no_request))) == 2
    end

    test "for an API or domain that exOS does not route is refused", ctx do
      router = router(ctx)
      request = %{api: :preview, method: "GET", path: "/"}

      assert {:error, %Error{code: :invalid_request, outcome: :not_sent}} =
               Client.request(ctx.client, @owner, request)

      assert ExOSRouter.requests(router) == []

      other = %{ctx.client | domain: "other.internal"}
      assert refused(other, %{request | api: :incus}) == {403, "host_not_routed", nil}
      assert {:error, %Error{}} = Client.new(ctx.state, ctx.uid, options(ctx.key, "Bad Domain"))
    end

    test "lives no longer than the caller's budget or the contract's limit", ctx do
      router = router(ctx)

      for {timeout, longest} <- [{2_000, 2_000}, {3_600_000, 300_000}] do
        request = %{api: :core, method: "GET", path: "/catalog"}
        assert {:ok, _} = Client.request(ctx.client, @owner, request, timeout_ms: timeout)
        claims = router |> ExOSRouter.requests() |> List.last() |> claims()
        lifetime = claims["deadline"] - claims["issued_at"]
        assert lifetime in (longest - 1_000)..longest
      end
    end
  end

  describe "exOS refuses" do
    test "an assertion it has seen, one moved to another host, and a forged or expired one",
         ctx do
      router = router(ctx)
      request = %{api: :docker, method: "GET", path: "/containers/json"}
      assert {:ok, %Response{status: 200}} = Client.request(ctx.client, @owner, request)
      [%{raw: raw}] = ExOSRouter.requests(router)

      assert raw_request(ctx.path, raw) =~ "assertion_replayed"

      moved = String.replace(raw, "host: docker.", "host: incus.")
      assert raw_request(ctx.path, moved) =~ ~r/request_mismatch.*"host"|"host".*request_mismatch/

      {:ok, signer, _der} = Teals.MLDSA65.generate_key()
      forger = %{ctx.client | key: %{ctx.key | signer: signer}}
      assert refused(forger, request) == {401, "signature_invalid", nil}

      now = System.os_time(:millisecond)

      claims =
        raw
        |> claims_of()
        |> Map.drop(["body", "headers_sha256"])
        |> Map.merge(%{"issued_at" => now - 60_000, "deadline" => now - 31_000})

      {:ok, expired, nil} = Signer.sign(ctx.key.signer, claims, [], "")
      raw = String.replace(raw, ~r/exos-assertion: \S+/, "exos-assertion: " <> expired)
      assert raw_request(ctx.path, raw) =~ "assertion_expired"
    end

    test "a caller without the scope of the API", ctx do
      router(ctx)
      agent = %{principal: "agent", scopes: ["catalog.read"]}
      request = %{api: :incus, method: "GET", path: "/1.0"}
      assert refused(ctx.client, request, agent) == {403, "scope_missing", "incus.native"}
    end

    test "and its answer is a response, also when its router reports an outage", ctx do
      body = ~s({"error":{"code":"exos_unavailable"}})
      router(ctx, handler: fn _ -> {503, [{"retry-after", "1"}], body} end)
      request = %{api: :core, method: "GET", path: "/catalog"}

      assert {:ok, %Response{status: 503, body: ^body, headers: headers}} =
               Client.request(ctx.client, @owner, request)

      assert {"retry-after", "1"} in headers
    end
  end

  describe "a request body" do
    test "within the inline limit is bound by length and digest", ctx do
      parent = self()
      router(ctx, handler: fn request -> send(parent, request) && {200, [], ""} end)

      for {body, bytes} <- [
            {"", ""},
            {<<0, 255, 13, 10>>, <<0, 255, 13, 10>>},
            {{:stream, 5, parts(["ab", "", "cde"])}, "abcde"},
            {{:stream, 0, parts([""])}, ""}
          ] do
        request = %{api: :core, method: "POST", path: "/executions", body: body}
        assert {:ok, %Response{status: 200}} = Client.request(ctx.client, @owner, request)
        assert_receive %{body: ^bytes, sent: ^bytes, claims: claims, headers: headers}
        assert claims["body"]["length"] == byte_size(bytes)
        assert {"content-length", Integer.to_string(byte_size(bytes))} in headers
      end
    end

    test "above the limit or of unknown length is refused before anything is sent", ctx do
      router = router(ctx)
      client = client(ctx.state, ctx.uid, ctx.key)
      unread = fn -> flunk("the body was read") end

      for body <- [
            :binary.copy("x", @inline_limit + 1),
            {:stream, @inline_limit + 1, unread},
            {:stream, nil, unread}
          ] do
        request = %{api: :docker, method: "POST", path: "/images/load", body: body}

        assert {:error, %Error{code: :streaming_unavailable, outcome: :not_sent}} =
                 Client.request(client, @owner, request)
      end

      assert ExOSRouter.requests(router) == []
    end

    test "above the limit or of unknown length ends with the signed end record", ctx do
      parent = self()
      router(ctx, handler: fn request -> send(parent, request) && {200, [], ""} end)
      large = :binary.copy("x", @inline_limit + 1)

      for {body, size} <- [
            {large, @inline_limit + 1},
            {{:stream, @inline_limit + 1, parts([large])}, @inline_limit + 1},
            {{:stream, nil, parts(["a", "", "bc"])}, 3},
            {{:stream, nil, parts([""])}, 0}
          ] do
        request = %{
          api: :docker,
          method: "POST",
          path: "/images/load",
          body: body,
          headers: [{"trailer", "exos-body-sha256, x-other"}, {"transfer-encoding", "chunked"}]
        }

        assert {:ok, %Response{status: 200}} = Client.request(ctx.client, @owner, request)
        # The fixture has verified the record and removed it from the body.
        assert_receive %{claims: claims, headers: headers, body: bytes, sent: sent}
        assert byte_size(bytes) == size
        assert byte_size(sent) == size + 3_365
        assert claims["body"] == %{"streamed" => true}
        refute List.keymember?(headers, "trailer", 0)
      end
    end

    test "is passed on as it arrives, without being collected first", ctx do
      parent = self()

      read = fn socket ->
        read_until(socket, "", "first")
        send(parent, :first_arrived)
        rest = read_until({elem(socket, 0), ""}, "", "\r\n0\r\n\r\n")
        send(parent, {:rest, rest})
        :gen_tcp.send(elem(socket, 0), "HTTP/1.1 200 OK\r\ncontent-length: 0\r\n\r\n")
      end

      router(ctx,
        admit: false,
        handler: fn request -> {:raw, fn socket -> read.({socket, request.rest}) end} end
      )

      reader = fn ->
        {:more, "first",
         fn ->
           assert_receive :first_arrived, 5_000
           {:done, "second"}
         end}
      end

      request = %{api: :docker, method: "POST", path: "/build", body: {:stream, nil, reader}}
      assert {:ok, %Response{status: 200}} = Client.request(ctx.client, @owner, request)
      assert_receive {:rest, rest}
      assert rest =~ "second"
      assert rest =~ "exos-body-end/1"
    end

    test "that fails, ends early or runs over leaves no valid end, and is not sent again", ctx do
      parent = self()
      router = router(ctx, handler: fn _ -> send(parent, :completed) && {200, [], ""} end)
      part = :binary.copy("x", 1_000)

      for {{length, reader}, count} <-
            Enum.with_index(
              [
                {nil, fn -> {:more, part, fn -> {:error, :closed} end} end},
                {@inline_limit + 1, parts([part, part])},
                {@inline_limit + 1, parts([:binary.copy("x", @inline_limit), "xx"])}
              ],
              1
            ) do
        request = %{api: :docker, method: "POST", path: "/build", body: {:stream, length, reader}}

        assert {:error, %Error{code: :body_incomplete, outcome: :unknown}} =
                 Client.request(ctx.client, @owner, request)

        # The connection can close before the fixture has read the request.
        wait_until(fn -> length(ExOSRouter.requests(router)) == count end)
      end

      refute_receive :completed, 100
      assert length(ExOSRouter.requests(router)) == 3
      assert mailbox() == []
    end

    test "that fits inline but does not arrive whole sends nothing", ctx do
      router = router(ctx)

      for reader <- [
            fn -> {:more, "ab", fn -> {:error, :closed} end} end,
            parts(["ab"]),
            parts(["ab", "cdef"])
          ] do
        request = %{api: :core, method: "POST", path: "/executions", body: {:stream, 5, reader}}

        assert {:error, %Error{code: :body_incomplete, outcome: :not_sent}} =
                 Client.request(ctx.client, @owner, request)
      end

      assert ExOSRouter.requests(router) == []
    end

    test "stops when exOS refuses the request before the body is complete", ctx do
      router = router(ctx)
      agent = %{principal: "agent", scopes: ["catalog.read"]}
      endless = {:stream, nil, endless(:binary.copy("x", 65_536))}
      inline = :binary.copy("x", @inline_limit)

      for {body, count} <- Enum.with_index([endless, inline], 1) do
        request = %{api: :docker, method: "POST", path: "/build", body: body}
        assert refused(ctx.client, request, agent) == {403, "scope_missing", "docker.engine"}
        assert length(ExOSRouter.requests(router)) == count
      end

      assert mailbox() == []
    end

    # The next write fails and closes the socket, often before the runtime has
    # read the answer. One request can miss that order, so there are many.
    test "keeps an answer that comes with the close right before a write", ctx do
      parent = self()

      hand_over = fn socket ->
        send(parent, {:socket, socket})
        Process.sleep(:infinity)
      end

      router(ctx, admit: false, handler: fn _ -> {:raw, hand_over} end)
      complete = "HTTP/1.1 403 Fixture\r\ncontent-length: 7\r\n\r\nrefused"

      for {answer, expected} <- [
            {complete, {403, "refused"}},
            {binary_part(complete, 0, byte_size(complete) - 1), {:exos_unavailable, :unknown}},
            {binary_part(complete, 0, 30), {:exos_unavailable, :unknown}},
            {"", {:exos_unavailable, :unknown}}
          ],
          _ <- 1..300 do
        # The reader runs in the client's process, between two of its writes.
        refuse = fn ->
          receive do
            {:socket, socket} ->
              :ok = :gen_tcp.send(socket, answer)
              :ok = :gen_tcp.close(socket)
          end

          {:more, "b", endless("c")}
        end

        body = {:stream, nil, fn -> {:more, "a", refuse} end}
        assert outcome(ctx.client, body) == expected
      end

      assert mailbox() == []
    end

    # In two pieces: about one request in 300 has read only the first when a
    # write fails.
    test "that fits inline keeps an answer that comes with the close", ctx do
      refuse = fn socket ->
        :gen_tcp.send(socket, "HTTP/1.1 403 Fixture\r\ncontent-length: 7\r\n\r\n")
        :gen_tcp.send(socket, "refused")
      end

      router(ctx, admit: false, handler: fn _ -> {:raw, refuse} end)
      body = :binary.copy("x", @inline_limit)

      for _ <- 1..2_000, do: assert(outcome(ctx.client, body) == {403, "refused"})
      assert mailbox() == []
    end

    test "does not wait for a router that has answered and reads no more", ctx do
      stay = fn socket ->
        Process.sleep(50)
        :gen_tcp.send(socket, "HTTP/1.1 403 Fixture\r\ncontent-length: 7\r\n\r\nrefused")
        Process.sleep(:infinity)
      end

      router(ctx, admit: false, handler: fn _ -> {:raw, stay} end)
      {time, result} = :timer.tc(fn -> outcome(ctx.client, held_back()) end)
      assert result == {403, "refused"}
      assert time < 2_000_000
    end

    test "leaves no descriptor behind", ctx do
      router(ctx)
      agent = %{principal: "agent", scopes: ["catalog.read"]}
      failing = fn -> {:error, :closed} end

      for {caller, body} <- [
            {@owner, "{}"},
            {agent, "{}"},
            {@owner, {:stream, nil, parts(["ab"])}},
            {@owner, {:stream, nil, fn -> {:more, "ab", failing} end}}
          ] do
        request = %{api: :docker, method: "POST", path: "/build", body: body}
        Client.request(ctx.client, caller, request)
        assert :socket.which_sockets(self()) == []
      end
    end

    # A read that blocks in the kernel would hold a scheduler until the router
    # closes, and no deadline could end it.
    test "leaves the wait for the rest of an answer to the deadline", ctx do
      stall = fn socket ->
        for part <- ["HTTP/1.1 200 Fixture\r\ncontent-length: 7\r\n\r\n", "p", "a"] do
          :ok = :gen_tcp.send(socket, part)
          Process.sleep(50)
        end

        Process.sleep(3_000)
      end

      router(ctx, admit: false, handler: fn _ -> {:raw, stall} end)

      for body <- ["{}", {:stream, nil, parts(["{}"])}] do
        request = %{api: :docker, method: "POST", path: "/build", body: body}

        assert {:error, %Error{code: :timeout, outcome: :unknown}} =
                 Client.request(ctx.client, @owner, request, timeout_ms: 1_000)
      end
    end

    test "that fails after exOS refused the request reports the refusal", ctx do
      router(ctx)
      agent = %{principal: "agent", scopes: ["catalog.read"]}

      # The refusal arrives while the reader still waits for the client.
      late = fn result ->
        fn ->
          {:more, "x",
           fn ->
             # It has arrived well within this time.
             Process.sleep(1_000)
             result
           end}
        end
      end

      for result <- [{:error, :closed}, {:done, ""}, {:more, "", fn -> flunk("read again") end}] do
        body = {:stream, @inline_limit + 1, late.(result)}
        request = %{api: :docker, method: "POST", path: "/build", body: body}
        assert refused(ctx.client, request, agent) == {403, "scope_missing", "docker.engine"}
      end

      assert mailbox() == []
    end

    test "that delivers nothing ends at the deadline", ctx do
      parent = self()

      stuck = fn _socket ->
        send(parent, {:worker, self()})
        Process.sleep(:infinity)
      end

      router = router(ctx, admit: false, handler: fn _ -> {:raw, stuck} end)

      idle = fn idle ->
        Process.sleep(5)
        {:more, "", fn -> idle.(idle) end}
      end

      for {length, outcome} <- [{nil, :unknown}, {10, :not_sent}] do
        body = {:stream, length, fn -> idle.(idle) end}
        request = %{api: :docker, method: "POST", path: "/build", body: body}

        task =
          Task.async(fn -> Client.request(ctx.client, @owner, request, timeout_ms: 1_000) end)

        assert {:ok, {:error, %Error{code: :timeout, outcome: ^outcome}}} =
                 Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill)
      end

      # The fixture's worker ends with its router.
      assert_receive {:worker, worker}
      monitor = Process.monitor(worker)
      GenServer.stop(router, :shutdown)
      assert_receive {:DOWN, ^monitor, :process, _, _}, 1_000
    end

    test "whose reader raises closes the connection", ctx do
      parent = self()

      closed = fn socket ->
        send(parent, {:closed, read_until(socket, "", :closed)})
      end

      router(ctx, admit: false, handler: fn r -> {:raw, fn s -> closed.({s, r.rest}) end} end)
      reader = fn -> {:more, "a", fn -> raise "reader failed" end} end
      request = %{api: :docker, method: "POST", path: "/build", body: {:stream, nil, reader}}

      assert_raise RuntimeError, "reader failed", fn ->
        Client.request(ctx.client, @owner, request)
      end

      assert_receive {:closed, bytes}, 5_000
      refute bytes =~ "exos-body"
    end
  end

  describe "a request that may have been accepted" do
    for {name, answer, code} <- [
          {"the connection closes without an answer", :close, :exos_unavailable},
          {"the answer breaks off in its headers", "HTTP/1.1 200 OK\r\ncontent-",
           :exos_unavailable},
          {"the answer breaks off in its body", "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\nabc",
           :exos_unavailable},
          {"the answer is not HTTP", "nonsense\r\n\r\n", :invalid_response},
          {"the answer is an upgrade nobody asked for",
           "HTTP/1.1 101 Switching\r\nupgrade: tcp\r\n\r\n", :invalid_response},
          {"no answer comes in time", :silence, :timeout}
        ] do
      test "is reported as unknown and never sent again when #{name}", ctx do
        router = router(ctx, handler: fn _request -> broken(unquote(answer)) end)
        # Only an answer that never comes is waited for to the end.
        limit = if unquote(code) == :timeout, do: 1_000, else: 10_000

        for {method, count} <- Enum.with_index(~w(GET HEAD POST PUT PATCH DELETE), 1) do
          request = %{api: :docker, method: method, path: "/containers/create", body: ""}

          # A HEAD response has no body, so it cannot break off in one.
          case Client.request(ctx.client, @owner, request, timeout_ms: limit) do
            {:error, error} ->
              assert error == %Error{code: unquote(code), outcome: :unknown}

            {:ok, %Response{status: 200, body: ""}} ->
              assert method == "HEAD"
          end

          assert length(ExOSRouter.requests(router)) == count
        end

        # Leave time for a repeat that would come from a timer or a new connection.
        Process.sleep(50)
        assert length(ExOSRouter.requests(router)) == 6
        assert mailbox() == []
      end
    end
  end

  describe "nothing is sent" do
    test "without a socket, a listener or a private path", ctx do
      request = %{api: :core, method: "POST", path: "/executions", body: "{}"}

      assert Client.request(ctx.client, @owner, request) ==
               {:error, %Error{code: :exos_unavailable, outcome: :not_sent}}

      {:ok, listener} = :gen_tcp.listen(0, ip: {:local, String.to_charlist(ctx.path)})
      File.chmod!(ctx.path, 0o666)

      assert Client.request(ctx.client, @owner, request) ==
               {:error, %Error{code: :unsafe_socket, outcome: :not_sent}}

      File.chmod!(ctx.path, 0o600)
      :gen_tcp.close(listener)

      assert Client.request(ctx.client, @owner, request) ==
               {:error, %Error{code: :exos_unavailable, outcome: :not_sent}}
    end

    test "once the caller's budget is spent", ctx do
      router = router(ctx)

      slow = fn ->
        Process.sleep(30)
        {:done, "{}"}
      end

      request = %{api: :core, method: "POST", path: "/executions", body: {:stream, 2, slow}}

      assert Client.request(ctx.client, @owner, request, timeout_ms: 20) ==
               {:error, %Error{code: :timeout, outcome: :not_sent}}

      assert ExOSRouter.requests(router) == []
    end

    test "for a request or caller that cannot be signed", ctx do
      router = router(ctx)
      request = %{api: :core, method: "GET", path: "/catalog"}

      for {caller, request} <- [
            {%{@owner | principal: "bad principal"}, request},
            {%{@owner | scopes: ["Bad"]}, request},
            {%{scopes: []}, request},
            {Map.put(@owner, :tls_client, "typo"), request},
            {Map.put(@owner, :tls_client_sha256, nil), request},
            {@owner, %{request | path: "/a b"}},
            {@owner, %{request | path: "/a\r\nx: y"}},
            {@owner, %{request | path: "catalog"}},
            {@owner, %{request | method: "get it"}},
            {@owner, Map.put(request, :headers, [{"x-incus-a", "b\r\nc: d"}])}
          ] do
        assert Client.request(ctx.client, caller, request) ==
                 {:error, %Error{code: :invalid_request, outcome: :not_sent}}
      end

      assert Enum.reject(ExOSRouter.requests(router), &(&1 == :no_request)) == []
    end
  end

  describe "a streamed response" do
    test "is read part by part, past the time allowed for its headers", ctx do
      parent = self()

      handler = fn _ ->
        {:raw,
         fn socket ->
           :gen_tcp.send(socket, "HTTP/1.1 100 Continue\r\n\r\n")

           :gen_tcp.send(
             socket,
             "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n3\r\none\r\n"
           )

           send(parent, {:streaming, self()})
           receive do: (:continue -> :ok)
           :gen_tcp.send(socket, "3\r\ntwo\r\n0\r\n\r\n")
         end}
      end

      router(ctx, handler: handler)
      request = %{api: :docker, method: "GET", path: "/containers/a/logs?follow=1"}
      assert {:ok, exchange} = Client.open(ctx.client, @owner, request, timeout_ms: 1_000)
      assert exchange.status == 200
      assert_receive {:streaming, fixture}
      assert {:ok, "one", exchange} = Client.next(exchange, 1_000)

      assert {:error, %Error{code: :timeout, outcome: :unknown}} = Client.next(exchange, 1_100)
      send(fixture, :continue)
      assert {:ok, "two", exchange} = Client.next(exchange, 1_000)
      assert :done = Client.next(exchange, 1_000)
      assert :ok = Client.close(exchange)
      assert :ok = Client.close(exchange)
      assert mailbox() == []
    end

    test "that breaks off delivers what arrived and then the failure", ctx do
      bytes = "HTTP/1.1 200 OK\r\ncontent-length: 9\r\n\r\nabc"
      router(ctx, handler: fn _ -> {:raw, &:gen_tcp.send(&1, bytes)} end)
      request = %{api: :docker, method: "GET", path: "/containers/a/logs"}
      assert {:ok, exchange} = Client.open(ctx.client, @owner, request)
      assert {:ok, "abc", exchange} = Client.next(exchange, 1_000)

      assert {:error, %Error{code: :exos_unavailable, outcome: :unknown}} =
               Client.next(exchange, 1_000)

      Client.close(exchange)
    end

    test "larger than the limit is refused by request/4", ctx do
      large = :binary.copy("x", 16 * 1_048_576 + 1)
      router(ctx, handler: fn _ -> {200, [], large} end)
      request = %{api: :docker, method: "GET", path: "/images/a/get"}

      assert {:error, %Error{code: :response_too_large, outcome: :unknown}} =
               Client.request(ctx.client, @owner, request)

      assert mailbox() == []
    end
  end

  test "logs, errors and inspected values show no key, assertion or signature", ctx do
    parent = self()
    router(ctx, handler: fn request -> send(parent, request) && :close end)
    request = %{api: :docker, method: "POST", path: "/build", body: {:stream, nil, parts(["a"])}}

    log =
      capture_log([level: :debug], fn ->
        assert {:error, error} = Client.request(ctx.client, @owner, request)
        send(parent, {:error, error})
      end)

    assert_receive %{raw: raw, sent: <<"a", _::binary-56, body_signature::binary>>}
    assert_receive {:error, error}
    [_, assertion] = Regex.run(~r/exos-assertion: (\S+)/, raw)
    ["v1", payload, signature] = String.split(assertion, ".")
    shown = log <> inspect(error) <> inspect(ctx.client, limit: :infinity)

    # As text, and as `inspect/1` shows bytes.
    encoded = Base.url_encode64(body_signature, padding: false)
    bytes = body_signature |> binary_part(0, 16) |> :binary.bin_to_list() |> Enum.join(", ")

    for secret <- [payload, signature, body_signature, encoded, bytes, "BEGIN PRIVATE"],
        do: refute(shown =~ secret)

    refute shown =~ Base.url_encode64(ctx.key.public_key, padding: false)
  end

  defp client(state, uid, key, opts \\ []) do
    {:ok, client} = Client.new(state, uid, options(key, "macus.internal") ++ opts)
    client
  end

  defp options(key, domain),
    do: [key: key, gateway: "macus", audience: "vz", target: "vz-1", domain: domain]

  defp router(ctx, opts \\ []) do
    seed = %{
      "version" => 1,
      "host_id" => "vz",
      "domain" => "macus.internal",
      "targets" => ["vz-1"],
      "gateways" => [%{"id" => "macus", "keys" => [Key.seed_entry(ctx.key)]}]
    }

    start_supervised!({ExOSRouter, [path: ctx.path, seed: seed] ++ opts})
  end

  defp refused(client, request, caller \\ @owner) do
    assert {:ok, %Response{status: status, body: body}} = Client.request(client, caller, request)
    error = Jason.decode!(body)["error"]
    {status, error["code"], error["field"]}
  end

  # The socket buffer has no room for the second part, so the runtime holds it
  # while the reader waits for the third.
  defp held_back do
    part = :binary.copy("x", 5_000)

    late = fn ->
      Process.sleep(200)
      {:done, part}
    end

    {:stream, nil, fn -> {:more, part, fn -> {:more, part, late} end} end}
  end

  defp outcome(client, body) do
    request = %{api: :docker, method: "POST", path: "/build", body: body}

    case Client.request(client, @owner, request) do
      {:ok, response} -> {response.status, response.body}
      {:error, error} -> {error.code, error.outcome}
    end
  end

  # The bytes of a request without a body, as another process could send them.
  defp raw_request(path, raw) do
    {:ok, socket} =
      :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [:binary, active: false])

    :ok = :gen_tcp.send(socket, raw <> "\r\n\r\n")
    answer = read_until({socket, ""}, "", :closed)
    :gen_tcp.close(socket)
    answer
  end

  defp read_until({socket, buffered}, read, pattern) do
    read = read <> buffered

    if is_binary(pattern) and read =~ pattern do
      read
    else
      case :gen_tcp.recv(socket, 0, 5_000) do
        {:ok, bytes} -> read_until({socket, bytes}, read, pattern)
        {:error, _} -> read
      end
    end
  end

  defp claims(%{raw: raw}), do: claims_of(raw)

  defp claims_of(raw) do
    [_, payload] = Regex.run(~r/exos-assertion: v1\.([^.]+)\./, raw)
    payload |> Base.url_decode64!(padding: false) |> Jason.decode!()
  end

  defp parts([last]), do: fn -> {:done, last} end
  defp parts([part | rest]), do: fn -> {:more, part, parts(rest)} end

  defp endless(bytes), do: fn -> {:more, bytes, endless(bytes)} end

  defp broken(:close), do: :close
  defp broken(:silence), do: {:raw, fn socket -> :gen_tcp.recv(socket, 0, 5_000) end}
  defp broken(bytes), do: {:raw, fn socket -> :gen_tcp.send(socket, bytes) end}

  defp wait_until(condition, tries \\ 500) do
    cond do
      condition.() -> :ok
      tries == 0 -> flunk("the condition was never met")
      true -> Process.sleep(5) && wait_until(condition, tries - 1)
    end
  end

  defp mailbox do
    {:messages, messages} = Process.info(self(), :messages)
    messages
  end
end
