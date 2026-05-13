defmodule AshStorage.BlobIO.Writer do
  @moduledoc """
  BlobIO write phase.

  The writer accepts logical bytes or file-like inputs, runs write layers, sends
  the resulting bytes to the storage service, and creates the blob resource row.
  Layer metadata emitted during the write is stored on the blob so reads can
  reconstruct the required layer chain later. Layers that need the created blob
  can carry runtime-only state in `write_finalizations` and observe the
  post-create `write_finalized/2` phase.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Layers
  alias AshStorage.BlobIO.Operation.{BlobDraft, ServiceState}
  alias AshStorage.BlobIO.Support
  alias AshStorage.Info

  defmodule Operation do
    @moduledoc """
    Phase-local state passed through write layers.

    `data` starts as logical bytes and may be transformed before upload.
    `draft` carries the blob row attributes that layers can adjust before the
    record is created. `write_finalizations` carries ephemeral layer state to
    post-create callbacks and is never persisted.
    """

    defstruct [
      :blob_context,
      :input,
      :data,
      :draft,
      :service,
      :blob,
      action: :create,
      ash_opts: [],
      layer_metadata: [],
      write_finalizations: [],
      layers: [],
      call_opts: []
    ]

    @typedoc "Mutable operation payload for logical blob writes."
    @type t :: %__MODULE__{
            blob_context: BlobContext.t(),
            input: term(),
            data: binary(),
            draft: BlobDraft.t(),
            service: ServiceState.t(),
            blob: struct() | nil,
            action: atom(),
            ash_opts: keyword(),
            layer_metadata: [map()],
            write_finalizations: [AshStorage.BlobIO.Operation.LayerFinalization.t()],
            layers: [AshStorage.BlobIO.Layer.spec()],
            call_opts: keyword()
          }
  end

  @doc """
  Write logical bytes through BlobIO and create a blob record.

  Service upload happens before `Ash.create/3`, preserving the existing
  behavior where adapter upload errors return before any blob row is created.
  """
  def write(input, %BlobContext{} = bctx, opts) when is_list(opts) do
    with {:ok, {service_mod, service_opts}} <- Support.resolve_service(bctx, opts) do
      operation =
        %Operation{
          blob_context: bctx,
          input: input,
          data: Support.input_to_binary(input),
          draft: BlobDraft.new(opts),
          action: Keyword.get(opts, :action, :create),
          ash_opts: Keyword.get(opts, :ash_opts, []),
          call_opts: opts,
          service: ServiceState.new(service_mod, service_opts),
          layers: Support.layers_for(bctx, opts)
        }
        |> Support.put_service_context()

      with {:ok, operation} <- Layers.run(:write, operation),
           operation = put_size_attrs(operation),
           operation = Support.put_service_context(operation),
           {:ok, service_attrs} <-
             Support.normalize_upload(
               operation.service.mod.upload(
                 operation.draft.key,
                 operation.data,
                 operation.service.context
               )
             ) do
        blob_resource = Info.storage_blob_resource!(operation.blob_context.resource)

        blob_attrs =
          %{
            key: operation.draft.key,
            filename: operation.draft.filename,
            content_type: operation.draft.content_type,
            byte_size: operation.draft.byte_size,
            checksum: operation.draft.checksum,
            service_name: operation.service.mod,
            service_opts:
              Support.persistable_service_opts(operation.service.mod, operation.service.opts),
            metadata:
              Support.put_layer_metadata(operation.draft.metadata, operation.layer_metadata)
          }
          |> Map.merge(operation.draft.attrs)
          |> Map.merge(service_attrs)

        with {:ok, blob} <-
               Ash.create(
                 blob_resource,
                 blob_attrs,
                 Keyword.merge(operation.ash_opts, action: operation.action)
               ),
             operation = put_blob(operation, blob),
             {:ok, operation} <- Layers.run(:write_finalized, operation) do
          {:ok, operation.blob}
        end
      end
    end
  end

  defp put_size_attrs(%Operation{data: data} = operation) when is_binary(data) do
    draft = %{
      operation.draft
      | checksum: :crypto.hash(:md5, data) |> Base.encode64(),
        byte_size: byte_size(data)
    }

    %{operation | draft: draft}
  end

  defp put_blob(%Operation{} = operation, blob) do
    operation
    |> Map.put(:blob, blob)
    |> Map.put(:blob_context, BlobContext.put_blob(operation.blob_context, blob))
    |> Support.put_service_context()
  end
end
