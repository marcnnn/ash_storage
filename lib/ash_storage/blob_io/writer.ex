defmodule AshStorage.BlobIO.Writer do
  @moduledoc """
  BlobIO write phase.

  The writer accepts logical bytes or file-like inputs, runs write layers, sends
  the resulting bytes to the storage service, and creates the blob resource row.
  Layer metadata emitted during the write is stored on the blob so reads can
  reconstruct the required layer chain later.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Layers
  alias AshStorage.BlobIO.Support
  alias AshStorage.Info
  alias AshStorage.Service

  defmodule Operation do
    @moduledoc """
    Phase-local state passed through write layers.

    `data` starts as logical bytes and may be transformed before upload.
    `blob_metadata`, `blob_attrs`, and `layer_metadata` contribute to the
    created blob record.
    """

    defstruct [
      :blob_context,
      :input,
      :data,
      :key,
      :filename,
      :content_type,
      :checksum,
      :byte_size,
      :service_mod,
      :service_ctx,
      :blob,
      action: :create,
      ash_opts: [],
      blob_attrs: %{},
      blob_metadata: %{},
      layer_metadata: [],
      layers: [],
      call_opts: [],
      service_opts: []
    ]

    @typedoc "Mutable operation payload for logical blob writes."
    @type t :: %__MODULE__{
            blob_context: BlobContext.t(),
            input: term(),
            data: binary(),
            key: String.t(),
            filename: String.t(),
            content_type: String.t(),
            checksum: String.t() | nil,
            byte_size: non_neg_integer() | nil,
            service_mod: module(),
            service_ctx: Service.Context.t(),
            blob: struct() | nil,
            action: atom(),
            ash_opts: keyword(),
            blob_attrs: map(),
            blob_metadata: map(),
            layer_metadata: [map()],
            layers: [AshStorage.BlobIO.Layer.spec()],
            call_opts: keyword(),
            service_opts: keyword()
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
          key: Keyword.get_lazy(opts, :key, &AshStorage.generate_key/0),
          filename: Keyword.fetch!(opts, :filename),
          content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
          blob_metadata: Keyword.get(opts, :metadata, %{}),
          action: Keyword.get(opts, :action, :create),
          ash_opts: Keyword.get(opts, :ash_opts, []),
          blob_attrs: Keyword.get(opts, :blob_attrs, %{}),
          call_opts: opts,
          service_mod: service_mod,
          service_opts: service_opts,
          layers: Support.layers_for(bctx, opts)
        }
        |> Support.put_service_context()

      with {:ok, operation} <- Layers.run(:write, operation),
           operation = put_size_attrs(operation),
           operation = Support.put_service_context(operation),
           {:ok, service_attrs} <-
             Support.normalize_upload(
               operation.service_mod.upload(
                 operation.key,
                 operation.data,
                 operation.service_ctx
               )
             ) do
        blob_resource = Info.storage_blob_resource!(operation.blob_context.resource)

        blob_attrs =
          %{
            key: operation.key,
            filename: operation.filename,
            content_type: operation.content_type,
            byte_size: operation.byte_size,
            checksum: operation.checksum,
            service_name: operation.service_mod,
            service_opts:
              Support.persistable_service_opts(operation.service_mod, operation.service_opts),
            metadata:
              Support.put_layer_metadata(operation.blob_metadata, operation.layer_metadata)
          }
          |> Map.merge(operation.blob_attrs)
          |> Map.merge(service_attrs)

        Ash.create(
          blob_resource,
          blob_attrs,
          Keyword.merge(operation.ash_opts, action: operation.action)
        )
      end
    end
  end

  defp put_size_attrs(%Operation{data: data} = operation) when is_binary(data) do
    %{
      operation
      | checksum: :crypto.hash(:md5, data) |> Base.encode64(),
        byte_size: byte_size(data)
    }
  end
end
