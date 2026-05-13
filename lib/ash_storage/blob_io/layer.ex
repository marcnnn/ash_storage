defmodule AshStorage.BlobIO.Layer do
  @moduledoc """
  Behaviour for modules that participate in the BlobIO layer chain.

  Layers are part of the logical BlobIO path. They may transform bytes, affect
  serving policy, or reject/adjust direct-upload preparation. A layer may be
  configured on the storage DSL, on an attachment, or passed explicitly to raw
  handoff calls with `:layers`. Layers that need the created blob row can store
  runtime-only state during `write/2` and observe it in `write_finalized/2`.

  Layer stacks wrap and unwrap like an onion: writes call `write/2` in
  configured order, reads call `read/2` in reverse persisted order, and
  `write_finalized/2` runs after blob creation in configured write order.

  Durable blob metadata stores layer ids, versions, and layer metadata.
  Encrypted key material can be layer metadata, but runtime modules, key-manager
  modules, vault modules, plaintext keys, and raw secrets belong in runtime
  configuration. Runtime configuration maps persisted ids back to layer modules.

  The generic layer model is documented in the `Layers` guide. The
  bundled encryption layer and key-manager behavior are documented separately
  in the `Encryption` guide.
  """

  alias AshStorage.BlobIO.DirectUploads
  alias AshStorage.BlobIO.Operation.LayerFinalization
  alias AshStorage.BlobIO.Reader
  alias AshStorage.BlobIO.Serving
  alias AshStorage.BlobIO.Writer

  @type spec :: module() | {module(), keyword()}
  @type result(struct) :: {:ok, struct} | {:error, term()}

  @doc """
  Return the durable id for this configured layer.

  The id is persisted on blobs and used to match future reads to the runtime
  layer module/options that know how to interpret that metadata.
  """
  @callback layer_id(keyword()) :: String.t()

  @doc "Transform logical write bytes or metadata before service upload."
  @callback write(Writer.Operation.t(), keyword()) :: result(Writer.Operation.t())

  @doc "Observe a completed write after the service upload and blob row creation."
  @callback write_finalized(Writer.Operation.t(), keyword()) :: result(Writer.Operation.t())

  @doc "Transform raw stored bytes back into logical bytes after service download."
  @callback read(Reader.Operation.t(), keyword()) :: result(Reader.Operation.t())

  @doc "Adjust or select the serving strategy for URL generation."
  @callback serving(Serving.Operation.t(), keyword()) :: result(Serving.Operation.t())

  @doc "Adjust pending blob attributes or service options before direct upload."
  @callback direct_upload(DirectUploads.Operation.t(), keyword()) ::
              result(DirectUploads.Operation.t())

  @optional_callbacks write: 2, write_finalized: 2, read: 2, serving: 2, direct_upload: 2

  @doc "Return the durable layer id for a configured layer spec."
  def layer_id(module) when is_atom(module), do: layer_id({module, []})

  def layer_id({module, opts}) when is_atom(module) and is_list(opts) do
    module.layer_id(opts)
  end

  @doc "Append durable layer metadata while preparing a blob write."
  def put_metadata(context, layer_id, metadata, opts \\ [])

  def put_metadata(%Writer.Operation{} = write, layer_id, metadata, opts) when is_map(metadata) do
    put_layer_metadata(write, layer_id, metadata, opts)
  end

  def put_metadata(%DirectUploads.Operation{} = direct_upload, layer_id, metadata, opts)
      when is_map(metadata) do
    put_layer_metadata(direct_upload, layer_id, metadata, opts)
  end

  defp put_layer_metadata(context, layer_id, metadata, opts) do
    entry = %{
      "layer_id" => to_string(layer_id),
      "version" => Keyword.get(opts, :version, 1),
      "metadata" => metadata
    }

    %{context | layer_metadata: List.insert_at(context.layer_metadata, -1, entry)}
  end

  @doc """
  Append runtime-only state for a layer's `write_finalized/2` callback.

  This state is carried in memory between write preparation and blob creation.
  It is never persisted in blob metadata.
  """
  def put_write_finalization(%Writer.Operation{} = write, layer_id, state) do
    entry = %LayerFinalization{layer_id: to_string(layer_id), state: state}

    %{write | write_finalizations: List.insert_at(write.write_finalizations, -1, entry)}
  end

  @doc "Fetch persisted metadata entries for a layer id."
  def metadata(%{layer_metadata: entries}, layer_id) do
    layer_id = to_string(layer_id)

    Enum.filter(entries || [], fn
      %{"layer_id" => ^layer_id} -> true
      _entry -> false
    end)
  end

  @doc "Fetch runtime-only write finalization entries for a layer id."
  def write_finalizations(%Writer.Operation{write_finalizations: entries}, layer_id) do
    layer_id = to_string(layer_id)

    Enum.filter(entries || [], fn
      %LayerFinalization{layer_id: ^layer_id} -> true
      _entry -> false
    end)
  end
end
