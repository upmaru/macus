defmodule Macus.ExOS.Error do
  @moduledoc """
  A request to exOS that Macus could not complete.

  `outcome` says what may have happened: `:not_sent` when no byte of the
  request was written, `:unknown` when exOS may have received and acted on
  it. Neither allows sending it again automatically, and `:unknown` must be
  reported as such.

  `code` is `:exos_unavailable` when nothing answers on the private socket. An
  answer from exOS, including a refusal or its router's own
  `exos_unavailable`, is a response and not this error. Errors contain no
  paths, headers, assertions or backend text.

  `:not_permitted`, `:other_target` and `:reader_key_missing` are Macus's own
  refusals of an agent's request (`Macus.ExOS.Agent`), and `:streaming_unavailable` is its refusal of a
  body above 4 MiB or of unknown length. They are always `:not_sent`.
  """

  @enforce_keys [:code, :outcome]
  defstruct [:code, :outcome]

  @type code ::
          :exos_unavailable
          | :unsafe_socket
          | :signer_unavailable
          | :invalid_request
          | :body_incomplete
          | :streaming_unavailable
          | :timeout
          | :invalid_response
          | :response_too_large
          | :not_permitted
          | :other_target
          | :reader_key_missing

  @type t :: %__MODULE__{code: code(), outcome: :not_sent | :unknown}
end
