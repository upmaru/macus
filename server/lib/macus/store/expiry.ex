defmodule Macus.Store.Expiry do
  @moduledoc """
  The periodic job that moves due records to `expired` as `system:macus`:
  active bearer tokens, issued trust tokens and waiting requests for a project
  whose `expires_at` has passed.

  Verification never waits for it: `Macus.Auth.Bearer` and enrollment
  refuse a token from the moment its expiry passes, so a late job never
  extends one. Neither does an answer of the owner to a request
  (`Macus.Access.Requests`). The interval is `config :macus, Macus.Store,
  expiry_interval:` in milliseconds (default one minute), or `:manual`,
  where only `run/2` expires (tests).
  """

  use GenServer

  require Logger

  alias Macus.Access.Requests
  alias Macus.Store
  alias Macus.Store.{BearerTokens, TrustTokens}

  @default_interval 60_000

  @doc "The expiry child for a prepared store."
  @spec child_specs(Store.t()) :: [Supervisor.child_spec()]
  def child_specs(%Store{} = store) do
    [
      Supervisor.child_spec({__MODULE__, store},
        id: {__MODULE__, Macus.Configuration.gateway_dir(store.state)}
      )
    ]
  end

  def start_link(store), do: GenServer.start_link(__MODULE__, store)

  @impl true
  def init(store) do
    interval =
      Application.get_env(:macus, Store, []) |> Keyword.get(:expiry_interval, @default_interval)

    schedule(interval)
    {:ok, %{store: store, interval: interval}}
  end

  @impl true
  def handle_info(:expire, %{store: store, interval: interval} = state) do
    case run(store, DateTime.utc_now()) do
      {:ok, _counts} -> :ok
      {:error, reason} -> Logger.warning("Store expiry skipped: #{inspect(reason)}")
    end

    schedule(interval)
    {:noreply, state}
  end

  defp schedule(:manual), do: :ok

  defp schedule(interval) when is_integer(interval),
    do: Process.send_after(self(), :expire, interval)

  @doc "Expires every due record of the store at `now`. Returns the counts."
  @spec run(Store.t(), DateTime.t()) ::
          {:ok,
           %{
             bearer_tokens: non_neg_integer(),
             trust_tokens: non_neg_integer(),
             project_requests: non_neg_integer()
           }}
          | {:error, term()}
  def run(%Store{state: state}, now) do
    case Store.run(state, fn ->
           %{
             bearer_tokens: BearerTokens.expire_due(now),
             trust_tokens: TrustTokens.expire_due(now),
             project_requests: Requests.expire_due(now)
           }
         end) do
      %{} = counts -> {:ok, counts}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end
end
