defmodule Macus.ExOS.HeadersTest do
  use ExUnit.Case, async: true

  alias Macus.ExOS.Headers

  test "removes every reserved name from headers and trailers in any case" do
    forged =
      for name <- ~w(exos-assertion Exos-Assertion EXOS-PRINCIPAL exos-gateway exos-scopes
                     exos-target exos-assertion-id exos-journal-sequence exos-client-sha256
                     exos-body-sha256 Exos-Body-Length exos-body-signature exos-deadline exos-),
          do: {name, "forged"}

    kept = [{"X-Exos-Note", "kept"}, {"exosphere", "kept"}, {"if-match", "\"a\""}]

    assert Headers.strip(Enum.intersperse(forged, {"accept", "*/*"}) ++ kept) |> Enum.uniq() ==
             [{"accept", "*/*"} | kept]

    assert Headers.forward(forged) == []
  end

  test "keeps every other header's value and order under a lowercase name" do
    headers = [
      {"X-Incus-Mode", "0640"},
      {"If-Match", " b "},
      {"Accept", "application/json"},
      {"if-match", "a"},
      {"X-Registry-Auth", "opaque"},
      {"X-Docker-Expose-Session-Uuid", "s"}
    ]

    assert Headers.forward(headers) ==
             for({name, value} <- headers, do: {String.downcase(name), value})
  end

  test "removes connection details, credentials and forwarding claims" do
    for name <- ~w(Authorization Connection Content-Length Cookie Expect Forwarded Host Keep-Alive
                   Proxy-Authorization Proxy-Connection TE Trailer Transfer-Encoding Upgrade
                   X-Forwarded-For X-Forwarded-Host X-Forwarded-Method X-Forwarded-Uri X-Real-IP) do
      assert Headers.forward([{name, "value"}, {"range", "bytes=0-1"}]) == [
               {"range", "bytes=0-1"}
             ]
    end
  end

  test "removes the names a connection header lists, so the router cannot drop them later" do
    headers = [
      {"Connection", "close, X-Incus-Mode"},
      {"x-incus-mode", "0777"},
      {"connection", "If-Match ,"},
      {"If-Match", "\"a\""},
      {"range", "bytes=0-1"}
    ]

    assert Headers.forward(headers) == [{"range", "bytes=0-1"}]
  end
end
