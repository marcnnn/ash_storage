defmodule AshStorage.BlobIO.DirectUploads do
  @moduledoc """
  BlobIO direct-upload preparation phase.

  Direct upload preparation creates a pending blob record and asks the storage
  service for client-side upload instructions. Direct-upload layers can adjust
  blob metadata or service options before the blob row and upload target are
  created.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Layers
  alias AshStorage.BlobIO.Support
  alias AshStorage.Info
  alias AshStorage.Service

  defmodule Operation do
    @moduledoc """
    Phase-local state passed through direct-upload layers.

    The operation contains the future blob attributes plus the service context
    that will be used to request upload instructions from the adapter.
    """

    defstruct [
      :bctx,
      :key,
      :filename,
      :content_type,
      :checksum,
      :byte_size,
      :service_mod,
      :service_ctx,
      :blob,
      :upload_info,
      ash_opts: [],
      layer_metadata: [],
      layers: [],
      metadata: %{},
      opts: [],
      service_opts: []
    ]

    @typedoc "Mutable operation payload for direct-upload preparation."
    @type t :: %__MODULE__{
            bctx: BlobContext.t(),
            key: String.t(),
            filename: String.t(),
            content_type: String.t(),
            checksum: String.t(),
            byte_size: non_neg_integer(),
            service_mod: module(),
            service_ctx: Service.Context.t(),
            blob: struct() | nil,
            upload_info: map() | nil,
            ash_opts: keyword(),
            layer_metadata: [map()],
            layers: [AshStorage.BlobIO.Layer.spec()],
            metadata: map(),
            opts: keyword(),
            service_opts: keyword()
          }
  end

  @doc """
  Create a pending blob and return service-specific direct-upload information.

  Layer metadata is stored on the pending blob exactly as it is for normal
  writes, allowing later reads or completion flows to understand the BlobIO
  chain that shaped the upload.
  """
  def prepare(%BlobContext{} = bctx, opts) when is_list(opts) do
    with {:ok, {service_mod, service_opts}} <- Support.resolve_service(bctx, opts) do
      operation =
        %Operation{
          bctx: bctx,
          key: Keyword.get_lazy(opts, :key, &AshStorage.generate_key/0),
          filename: Keyword.fetch!(opts, :filename),
          content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
          byte_size: Keyword.get(opts, :byte_size, 0),
          checksum: Keyword.get(opts, :checksum, ""),
          metadata: Keyword.get(opts, :metadata, %{}),
          ash_opts: Keyword.get(opts, :ash_opts, []),
          opts: opts,
          service_mod: service_mod,
          service_opts: service_opts,
          layers: Support.layers_for(bctx, opts, service_opts)
        }
        |> Support.put_service_context()

      with {:ok, operation} <- Layers.run(:direct_upload, operation),
           operation = Support.put_service_context(operation),
           blob_resource = Info.storage_blob_resource!(operation.bctx.resource),
           {:ok, blob} <-
             Ash.create(
               blob_resource,
               %{
                 key: operation.key,
                 filename: operation.filename,
                 content_type: operation.content_type,
                 byte_size: operation.byte_size,
                 checksum: operation.checksum,
                 service_name: operation.service_mod,
                 service_opts:
                   Support.persistable_service_opts(
                     operation.service_mod,
                     operation.service_opts
                   ),
                 metadata:
                   Support.put_layer_metadata(operation.metadata, operation.layer_metadata)
               },
               Keyword.merge(operation.ash_opts, action: :create)
             ),
           {:ok, upload_info} <-
             operation.service_mod.direct_upload(operation.key, operation.service_ctx) do
        {:ok, Map.put(upload_info, :blob, blob)}
      end
    end
  end
end
