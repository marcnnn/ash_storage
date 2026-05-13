defmodule AshStorage.BlobIO.Encryption.WriteFinalization do
  @moduledoc """
  Operation payload for post-write encryption key-manager finalization.

  `wrap_dek/3` runs before the blob row exists. Key managers that need the
  created blob can return an opaque handoff from `wrap_dek/3`; the encryption
  layer passes that handoff back in this struct after service upload and blob
  creation.

  The handoff is runtime-only and may contain sensitive material. It is not
  persisted in blob metadata.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Operation.{BlobDraft, ServiceState}

  defstruct [
    :blob_context,
    :blob,
    :layer_id,
    :metadata,
    :handoff,
    :draft,
    :service,
    layer_metadata: [],
    call_opts: []
  ]

  @type t :: %__MODULE__{
          blob_context: BlobContext.t(),
          blob: struct(),
          layer_id: String.t(),
          metadata: map(),
          handoff: term(),
          draft: BlobDraft.t(),
          service: ServiceState.t(),
          layer_metadata: [map()],
          call_opts: keyword()
        }
end
