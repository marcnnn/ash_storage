defmodule AshStorage.BlobIO.Encryption.RewrapOperation do
  @moduledoc """
  Operation payload for encryption envelope rewraps.

  Rewrap operations change persisted wrapped-DEK metadata without changing blob
  bytes. Key managers can inspect this struct to choose recipient sets, KMS
  keys, labels, tenants, actors, or other policy inputs.
  """

  alias AshStorage.BlobIO.BlobContext

  defstruct [
    :bctx,
    :blob,
    :layer_id,
    metadata: %{},
    layer_metadata: [],
    opts: []
  ]

  @type t :: %__MODULE__{
          bctx: BlobContext.t(),
          blob: struct(),
          layer_id: String.t(),
          metadata: map(),
          layer_metadata: [map()],
          opts: keyword()
        }
end
