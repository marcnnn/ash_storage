defmodule AshStorage.BlobIO.Reader do
  @moduledoc """
  BlobIO read phase.

  The reader downloads raw bytes from the configured storage service and then
  runs read layers to convert stored bytes back into logical bytes. Reads from a
  blob record use persisted layer metadata so the runtime layer chain matches
  the chain that wrote the blob.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Layers
  alias AshStorage.BlobIO.Support
  alias AshStorage.Service

  defmodule Operation do
    @moduledoc """
    Phase-local state passed through read layers.

    `data` starts as raw service bytes and should end as logical bytes. Read
    layers run in reverse write order.
    """

    defstruct [
      :blob_context,
      :blob,
      :key,
      :data,
      :service_mod,
      :service_ctx,
      layer_metadata: [],
      layers: [],
      call_opts: [],
      service_opts: []
    ]

    @typedoc "Mutable operation payload for logical blob reads."
    @type t :: %__MODULE__{
            blob_context: BlobContext.t(),
            blob: struct() | nil,
            key: String.t(),
            data: binary() | nil,
            service_mod: module(),
            service_ctx: Service.Context.t(),
            layer_metadata: [map()],
            layers: [AshStorage.BlobIO.Layer.spec()],
            call_opts: keyword(),
            service_opts: keyword()
          }
  end

  @doc """
  Read logical bytes for a persisted blob.

  Service options and layer metadata come from the blob record. Runtime layer
  modules are matched back to persisted layer ids before any bytes are returned.
  """
  def read(blob, %BlobContext{} = bctx, opts) when is_list(opts) do
    blob = Ash.load!(blob, :parsed_service_opts)
    service_opts = blob.parsed_service_opts || []
    bctx = BlobContext.put_blob(bctx, blob)
    layer_metadata = Support.layer_metadata_from_blob(blob)

    with {:ok, layers} <- Support.layers_for_read(bctx, opts, layer_metadata) do
      operation =
        %Operation{
          blob_context: bctx,
          blob: blob,
          key: blob.key,
          call_opts: opts,
          service_mod: blob.service_name,
          service_opts: service_opts,
          layer_metadata: layer_metadata,
          layers: layers
        }
        |> Support.put_service_context()

      with {:ok, data} <- operation.service_mod.download(operation.key, operation.service_ctx),
           {:ok, operation} <- Layers.run(:read, %{operation | data: data}) do
        {:ok, operation.data}
      end
    end
  end

  @doc """
  Read logical bytes directly from a service/key pair.

  This path is used by proxy serving, where there may not be a blob record or
  persisted layer metadata available.
  """
  def read_key(key, {service_mod, service_opts}, %BlobContext{} = bctx, opts)
      when is_binary(key) and is_list(service_opts) and is_list(opts) do
    operation =
      %Operation{
        blob_context: bctx,
        key: key,
        call_opts: opts,
        service_mod: service_mod,
        service_opts: service_opts,
        layers: Support.layers_for(bctx, opts)
      }
      |> Support.put_service_context()

    with {:ok, data} <- operation.service_mod.download(operation.key, operation.service_ctx),
         {:ok, operation} <- Layers.run(:read, %{operation | data: data}) do
      {:ok, operation.data}
    end
  end
end
