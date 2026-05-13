defmodule AshStorage.BlobIO.Encryption.KeyManager do
  @moduledoc """
  Behaviour for BlobIO encryption key managers.

  `AshStorage.BlobIO.Layer.Encryption` owns byte encryption and decryption. Key
  managers own only the data encryption key (DEK) lifecycle: wrapping a newly
  generated DEK into durable metadata on write, and unwrapping that metadata
  back into a DEK on read.

  Wrapped DEK metadata is persisted on the blob as layer metadata. It may be a
  self-contained wrapped DEK or a descriptor for an external envelope, but it
  must not contain plaintext keys or raw secret material. Vault modules, KMS
  clients, tenant policy, and credentials remain runtime configuration.

  Implement `rewrap_dek/3` when the backing key system can change the wrapped
  DEK metadata without exposing the DEK to application code. If it is omitted,
  `AshStorage.BlobIO.Encryption.rewrap/3` falls back to `unwrap_dek/3` followed
  by `wrap_dek/3`.

  Key managers that need the created blob row can return
  `{:ok, wrapped_dek, handoff}` from `wrap_dek/3` and implement
  `finalize_wrapped_dek/3`. The handoff is runtime-only and is passed back after
  service upload and blob creation.
  """

  alias AshStorage.BlobIO.Encryption.RewrapOperation
  alias AshStorage.BlobIO.Encryption.WriteFinalization
  alias AshStorage.BlobIO.Reader
  alias AshStorage.BlobIO.Writer

  @typedoc "Persistable wrapped-DEK metadata."
  @type wrapped_dek :: map()

  @typedoc """
  Runtime-only state passed from `wrap_dek/3` to `finalize_wrapped_dek/3`.
  """
  @type finalize_handoff :: term()

  @callback wrap_dek(binary(), Writer.Operation.t(), keyword()) ::
              {:ok, wrapped_dek()}
              | {:ok, wrapped_dek(), finalize_handoff()}
              | {:error, term()}

  @callback unwrap_dek(wrapped_dek(), Reader.Operation.t(), keyword()) ::
              {:ok, binary()} | {:error, term()}

  @callback rewrap_dek(wrapped_dek(), RewrapOperation.t(), keyword()) ::
              {:ok, wrapped_dek()} | {:error, term()}

  @callback finalize_wrapped_dek(wrapped_dek(), WriteFinalization.t(), keyword()) ::
              :ok | {:error, term()}

  @optional_callbacks rewrap_dek: 3, finalize_wrapped_dek: 3
end
