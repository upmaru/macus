defmodule Macus.Incus.Access.List do
  @moduledoc """
  Signs the list of the projects that exOS may use in Incus, in exOS's format
  `exos-incus-access/1`:

      v1.<base64url(payload)>.<base64url(signature)>
      signature = ML-DSA-65(gateway key, "exos-incus-access/1" <> <<0>> <> payload)

  The key is the one that signs requests (`Macus.ExOS.Key`). The prefix keeps
  the two apart: no signed request can pass as a list, and no list as one.

  The payload is canonical JSON without a key ID, because the format has none.
  Every field is checked here as exOS checks it, so a list that it would call
  malformed is never signed. `Macus.Store.ExOSAccess` has the numbers.
  """

  alias Teals.MLDSA65

  @format "exos-incus-access/1"
  @most 64
  @highest 9_007_199_254_740_991

  @identifier ~r/\A[A-Za-z0-9._:-]{1,128}\z/
  @start ~r/\A[0-9a-f]{32}\z/
  @project ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,254}\z/
  @fingerprint ~r/\A[0-9a-f]{64}\z/

  @typedoc """
  What a list says. `issuer` is the gateway of the seed and `target` its host
  ID. `start` is the value that exOS made at this start of the VM, from its
  report. `issued_at` is in Unix milliseconds. The order of `projects` and of
  `revoked` does not matter.
  """
  @type claims :: %{
          issuer: String.t(),
          target: String.t(),
          issued_at: non_neg_integer(),
          start: String.t(),
          revision: pos_integer(),
          generation: pos_integer(),
          projects: [String.t()],
          revoked: [String.t()]
        }

  @doc "Signs a list. An error names no value of it."
  @spec sign(MLDSA65.signing_key(), claims()) ::
          {:ok, String.t()} | {:error, :invalid_list | :unavailable}
  def sign(key, claims) do
    with {:ok, payload} <- payload(claims),
         {:ok, signature} <- signature(key, @format <> <<0>> <> payload) do
      {:ok, Enum.join(["v1", encode(payload), encode(signature)], ".")}
    end
  end

  defp payload(%{
         issuer: issuer,
         target: target,
         issued_at: issued_at,
         start: start,
         revision: revision,
         generation: generation,
         projects: projects,
         revoked: revoked
       }) do
    if matches?(issuer, @identifier) and matches?(target, @identifier) and
         matches?(start, @start) and issued_at in 0..@highest and revision in 1..@highest and
         generation in 1..@highest and items?(projects, @project) and
         items?(revoked, @fingerprint) do
      # In the order of their names. No admitted value needs an escape.
      [
        format: @format,
        generation: generation,
        issued_at: issued_at,
        issuer: issuer,
        projects: Enum.sort(projects),
        revision: revision,
        revoked: Enum.sort(revoked),
        start: start,
        target: target
      ]
      |> Jason.OrderedObject.new()
      |> Jason.encode()
    else
      {:error, :invalid_list}
    end
  end

  defp payload(_), do: {:error, :invalid_list}

  defp signature(key, message) do
    with {:error, _} <- MLDSA65.sign(key, message), do: {:error, :unavailable}
  end

  defp matches?(value, pattern), do: is_binary(value) and Regex.match?(pattern, value)

  defp items?(items, pattern) do
    is_list(items) and length(items) <= @most and Enum.all?(items, &matches?(&1, pattern)) and
      Enum.uniq(items) == items
  end

  defp encode(bytes), do: Base.url_encode64(bytes, padding: false)
end
