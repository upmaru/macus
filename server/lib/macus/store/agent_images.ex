defmodule Macus.Store.AgentImages do
  @moduledoc """
  The images that the owner allowed for agents (`Macus.Store.AgentImage`).

  Every function runs against the repo the caller selected with
  `Macus.Store.run/2`.
  """

  import Ecto.Query

  alias Macus.Repo
  alias Macus.Store.AgentImageVersion

  @doc """
  The name of each allowed image with the fingerprint of the version that the name
  means now, sorted by name. An image that the owner removed is not there, although
  exOS can still have its versions for a while.
  """
  @spec allowed() :: [{String.t(), String.t()}]
  def allowed do
    Repo.all(
      from v in AgentImageVersion,
        join: i in assoc(v, :agent_image),
        where: v.current_state == "current" and i.current_state == "active",
        order_by: i.name,
        select: {i.name, v.fingerprint}
    )
  end
end
