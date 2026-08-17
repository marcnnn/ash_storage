defmodule AshStorage.VariantGenerator do
  @moduledoc false

  alias AshStorage.BlobIO
  alias AshStorage.VariantDefinition

  @doc """
  Generate a variant blob from a source blob.

  Downloads the source, runs the transform, uploads the result, and creates a variant blob record.
  Returns `{:ok, variant_blob}` or `{:error, reason}`.

  Options:

    * `:actor` — actor on whose behalf the variant is generated
    * `:tenant` — tenant for the read and write

  Both are carried on the `BlobContext` handed to `BlobIO.read/2` and
  `BlobIO.write/3`, so layers that authorize per-actor (e.g. an encryption
  layer whose key manager unwraps the DEK for the reader) can see who is
  asking. Callers that have no actor — the `:run_pending_variants` Oban
  trigger — pass `nil`, and it is up to the layer to decide whether an
  actor-less derivation is permitted.
  """
  def generate(source_blob, variant_def, resource, attachment_def, opts \\ []) do
    {module, variant_opts} = VariantDefinition.normalize(variant_def)
    content_type = source_blob.content_type || "application/octet-stream"

    if module.accept?(content_type) do
      bctx =
        BlobIO.BlobContext.new(
          resource: resource,
          attachment: attachment_def,
          blob: source_blob,
          actor: Keyword.get(opts, :actor),
          tenant: Keyword.get(opts, :tenant),
          operation: :variant,
          variant: variant_def.name
        )

      do_generate(bctx, module, variant_opts, VariantDefinition.digest(variant_def))
    else
      {:error, :not_accepted}
    end
  end

  # The read and the write share one context: same resource, attachment, source
  # blob, actor, tenant and variant name. They were two identical structs before
  # the actor was threaded through, and keeping them one makes it impossible for
  # the write to be authorized differently than the read that fed it.
  defp do_generate(bctx, module, variant_opts, digest) do
    with {:ok, source_data} <- BlobIO.read(bctx.blob, bctx),
         {:ok, transform_result, variant_data} <- run_transform(module, variant_opts, source_data) do
      upload_and_create_variant(bctx, digest, transform_result, variant_data)
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp run_transform(module, opts, source_data) do
    source_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_src_#{AshStorage.generate_key()}")

    dest_path =
      Path.join(System.tmp_dir!(), "ash_storage_variant_dst_#{AshStorage.generate_key()}")

    File.write!(source_path, source_data)

    try do
      case module.transform(source_path, dest_path, opts) do
        {:ok, metadata} ->
          variant_data = File.read!(dest_path)
          {:ok, metadata, variant_data}

        {:error, reason} ->
          {:error, reason}
      end
    after
      File.rm(source_path)
      File.rm(dest_path)
    end
  end

  defp upload_and_create_variant(bctx, digest, transform_metadata, variant_data) do
    source_blob = bctx.blob
    variant_name = bctx.variant

    variant_content_type =
      Map.get(transform_metadata, :content_type, source_blob.content_type)

    variant_filename =
      Map.get(transform_metadata, :filename, "#{variant_name}_#{source_blob.filename}")

    extra_metadata =
      transform_metadata
      |> Map.drop([:content_type, :filename])

    BlobIO.write(variant_data, bctx,
      action: :create_variant,
      key: AshStorage.resolve_variant_key(source_blob.key),
      filename: variant_filename,
      content_type: variant_content_type,
      metadata: extra_metadata,
      blob_attrs: %{
        variant_of_blob_id: source_blob.id,
        variant_name: to_string(variant_name),
        variant_digest: digest
      }
    )
  end
end
