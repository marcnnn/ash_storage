defmodule AshStorage.BlobIO.Support do
  @moduledoc """
  Shared internal helpers for BlobIO phase modules.

  `Reader`, `Writer`, `DirectUploads`, and `Serving` own their phase-specific
  flow. `Support` owns the small translations those flows share:

  - resolving the storage service from explicit options or the attachment DSL
  - projecting `BlobContext` into the narrower `Service.Context`
  - collecting runtime layer configuration
  - embedding and reading durable layer metadata on blob records
  - normalizing input bytes and adapter upload return values

  Keep phase policy in the phase modules. Helpers here should either preserve
  existing service/Ash errors or perform simple data-shape conversion.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Layers
  alias AshStorage.Info
  alias AshStorage.Service.Context

  @metadata_key "ash_storage"
  @blob_io_key "blob_io"
  @layers_key "layers"

  @doc """
  Rebuild the service context for an operation from its current BlobIO context.

  Layers may adjust `bctx` or `service_opts`, so phases call this before and
  after running layers to keep the service adapter boundary in sync.
  """
  def put_service_context(%{bctx: %BlobContext{}, service_opts: service_opts} = operation) do
    service_ctx =
      operation.bctx
      |> BlobContext.to_service_context(service_opts)
      |> maybe_put_expected_md5(operation)

    %{operation | service_ctx: service_ctx}
  end

  @doc """
  Return read layers ordered according to persisted blob layer metadata.

  Reads must apply the same layer ids that wrote the blob, regardless of the
  order in the current runtime configuration. Missing persisted layer ids return
  `{:error, {:missing_blob_io_layer, id}}` so callers can fail explicitly.
  """
  def layers_for_read(bctx, opts, service_opts, layer_metadata) do
    bctx
    |> layers_for(opts, service_opts)
    |> Layers.order_by_metadata(layer_metadata)
  end

  @doc """
  Collect the configured runtime layer specs for an operation.

  Sources are intentionally additive: layers from the resolved service options,
  the current attachment service configuration when needed for reads, and
  per-call `:layers` options.
  """
  def layers_for(bctx, opts, service_opts) do
    [
      service_layer_specs(service_opts),
      context_service_layer_specs(bctx, opts, service_opts),
      Keyword.get(opts, :layers)
    ]
    |> Enum.flat_map(&Layers.normalize/1)
  end

  @doc """
  Resolve a service for forgiving serving operations.

  Serving uses `:not_servable`/`nil` instead of returning service-resolution
  errors, so this helper converts a failed strict resolution into `{nil, []}`.
  """
  def service_for_operation(bctx, opts) do
    case resolve_service(bctx, opts) do
      {:ok, service} -> service
      {:error, _reason} -> {nil, []}
    end
  end

  @doc """
  Resolve the storage service for strict BlobIO operations.

  An explicit `:service` option wins. Otherwise the service is looked up from
  `bctx.resource` and `bctx.attachment`. Missing configuration returns
  `{:error, :no_service_configured}`.
  """
  def resolve_service(bctx, opts) do
    case Keyword.fetch(opts, :service) do
      {:ok, {service_mod, service_opts}} -> {:ok, {service_mod, service_opts}}
      :error -> resolve_service_from_context(bctx)
    end
  end

  @doc "Extract persisted BlobIO layer metadata from a blob's metadata map."
  def layer_metadata_from_blob(%{metadata: metadata}) when is_map(metadata) do
    get_in(metadata, [@metadata_key, @blob_io_key, @layers_key]) || []
  end

  def layer_metadata_from_blob(_blob), do: []

  @doc """
  Store layer metadata under the reserved blob metadata path.

  User metadata is preserved. The reserved path is:
  `metadata["ash_storage"]["blob_io"]["layers"]`.
  """
  def put_layer_metadata(metadata, []), do: metadata

  def put_layer_metadata(metadata, layer_metadata) do
    ash_storage_metadata =
      metadata
      |> Map.get(@metadata_key, %{})
      |> ensure_map()

    blob_io_metadata =
      ash_storage_metadata
      |> Map.get(@blob_io_key, %{})
      |> ensure_map()
      |> Map.put(@layers_key, layer_metadata)

    Map.put(
      metadata,
      @metadata_key,
      Map.put(ash_storage_metadata, @blob_io_key, blob_io_metadata)
    )
  end

  @doc """
  Return the subset of service options that should be persisted on a blob.

  Services opt into persistence by implementing `service_opts_fields/0`; those
  fields are later reconstituted by the blob's `:parsed_service_opts`
  calculation for async/read flows.
  """
  def persistable_service_opts(service_mod, service_opts) do
    if function_exported?(service_mod, :service_opts_fields, 0) do
      fields = service_mod.service_opts_fields()
      field_names = Keyword.keys(fields)

      service_opts
      |> Keyword.take(field_names)
      |> Map.new()
    else
      %{}
    end
  end

  @doc "Materialize accepted BlobIO write inputs into a binary."
  def input_to_binary(%Ash.Type.File{} = file) do
    {:ok, device} = Ash.Type.File.open(file, [:read, :binary])
    data = IO.binread(device, :eof)
    File.close(device)
    data
  end

  def input_to_binary(%File.Stream{} = stream),
    do: Enum.into(stream, <<>>, &IO.iodata_to_binary/1)

  def input_to_binary(data) when is_binary(data), do: data
  def input_to_binary(data) when is_list(data), do: IO.iodata_to_binary(data)

  @doc """
  Normalize adapter upload return values into extra blob attributes.

  The service callback may return `:ok`, `{:ok, attrs}`, or `{:error, reason}`.
  BlobIO stores `attrs` on the blob record after a successful upload.
  """
  def normalize_upload(:ok), do: {:ok, %{}}
  def normalize_upload({:ok, attrs}) when is_map(attrs), do: {:ok, attrs}
  def normalize_upload({:error, _} = error), do: error

  defp maybe_put_expected_md5(%Context{} = ctx, operation) do
    Context.put_expected_md5(ctx, expected_md5(operation))
  end

  defp expected_md5(%{checksum: checksum}) when is_binary(checksum) and checksum != "",
    do: checksum

  defp expected_md5(%{blob: %{checksum: checksum}}) when is_binary(checksum) and checksum != "",
    do: checksum

  defp expected_md5(_operation), do: nil

  defp service_layer_specs(service_opts) do
    case Keyword.fetch(service_opts, :layers) do
      {:ok, layers} -> layers
      :error -> nil
    end
  end

  defp context_service_layer_specs(bctx, opts, service_opts) do
    if Keyword.has_key?(service_opts, :layers) or Keyword.has_key?(opts, :service) do
      nil
    else
      case resolve_service_from_context(bctx) do
        {:ok, {_service_mod, context_service_opts}} ->
          Keyword.get(context_service_opts, :layers)

        {:error, _reason} ->
          nil
      end
    end
  end

  defp resolve_service_from_context(%BlobContext{resource: resource, attachment: attachment})
       when not is_nil(resource) and not is_nil(attachment) do
    case Info.service_for_attachment(resource, attachment) do
      {:ok, service} -> {:ok, service}
      :error -> {:error, :no_service_configured}
    end
  end

  defp resolve_service_from_context(_bctx), do: {:error, :no_service_configured}

  defp ensure_map(value) when is_map(value), do: value
  defp ensure_map(_value), do: %{}
end
