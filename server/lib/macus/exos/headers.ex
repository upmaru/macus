defmodule Macus.ExOS.Headers do
  @moduledoc """
  Which of a client's headers may cross to exOS.

  `exos-*` names carry the gateway's own statements, so every client copy is
  removed, whatever its case, before Macus signs and adds its own. The other
  names removed here describe the client's connection to Macus, or are
  credentials that Macus has already checked:

    * hop-by-hop names, and those the client's `connection` header lists. One
      left in place could make the router drop a header after it was signed;
    * `host`, which Macus replaces with the canonical name of the API;
    * framing (`content-length`, `transfer-encoding`, `trailer`, `expect`),
      which Macus sets for the body it sends;
    * `authorization`, `proxy-authorization` and `cookie`;
    * `forwarded`, `x-forwarded-*` and `x-real-ip`, which the router sets.

  Everything else keeps its value and order.
  """

  @reserved "exos-"
  @dropped ~w(authorization connection content-length cookie expect forwarded host keep-alive
              proxy-authorization proxy-connection te trailer transfer-encoding upgrade x-real-ip)

  @type headers :: [{String.t(), String.t()}]

  @doc "Whether a name is reserved for the gateway's own headers and trailers."
  @spec reserved?(String.t()) :: boolean()
  def reserved?(name), do: name |> String.downcase(:ascii) |> String.starts_with?(@reserved)

  @doc "Removes every reserved name from client headers or trailers."
  @spec strip(headers()) :: headers()
  def strip(headers), do: Enum.reject(headers, fn {name, _} -> reserved?(name) end)

  @doc "The client headers to sign and send, with lowercase names."
  @spec forward(headers()) :: headers()
  def forward(headers) do
    headers = for {name, value} <- strip(headers), do: {String.downcase(name, :ascii), value}
    listed = connection_options(headers)

    Enum.reject(headers, fn {name, _} ->
      name in @dropped or name in listed or String.starts_with?(name, "x-forwarded-")
    end)
  end

  defp connection_options(headers) do
    for {"connection", value} <- headers,
        option <- String.split(value, ","),
        do: option |> String.trim() |> String.downcase(:ascii)
  end
end
