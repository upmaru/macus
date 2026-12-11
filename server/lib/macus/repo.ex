defmodule Macus.Repo do
  @moduledoc """
  The Ecto repository of the server's own store, SQLite at
  `<state-dir>/server/macus.db`.

  The repo is never started by name. `Macus.Store` starts one per served
  state, registered under that state, after its file checks; code reaches it
  through `Macus.Store.run/2`, which selects it as the dynamic repo of the
  calling process. Configuration lives in `config :macus, Macus.Repo`.
  """

  use Ecto.Repo, otp_app: :macus, adapter: Ecto.Adapters.SQLite3
end
