defmodule AshStorage.BlobIO.Encryption do
  @moduledoc """
  Helpers for BlobIO envelope-encrypted blobs.

  `AshStorage.BlobIO.Layer.Encryption` owns the read/write layer mechanics.
  This module owns encryption-specific operations that are not ordinary
  read/write phases.

  ## Rewrapping

  `rewrap/3` updates the persisted wrapped DEK metadata for an encrypted blob
  without downloading, decrypting, or re-uploading the blob bytes. This is useful
  for key rotation, recipient/key-policy changes, and promoting provisional
  keying rules to final rules.

  Rewrap only changes the envelope metadata. It is not a full re-encryption. If
  the ciphertext, algorithm, IV, tag, AAD, or DEK itself must change, write a new
  blob instead.

      {:ok, updated_blob} =
        AshStorage.BlobIO.Encryption.rewrap(blob, bctx,
          layer_id: "document-envelope",
          layers: [
            {AshStorage.BlobIO.Layer.Encryption,
             layer_id: "document-envelope",
             key_manager: {MyApp.DocumentKeyManager, policy: new_policy}}
          ],
          ash_opts: [actor: actor, tenant: tenant]
        )

  See the `BlobIO Encryption` guide for a complete application-driven rewrap
  example.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.Encryption.RewrapOperation
  alias AshStorage.BlobIO.Layer.Encryption, as: EncryptionLayer
  alias AshStorage.BlobIO.Support

  @doc """
  Rewrap an encrypted blob's DEK metadata without changing stored bytes.

  Options:

  - `:layers` - explicit runtime layer specs. If omitted, layers are resolved
    from the `BlobContext` resource and attachment.
  - `:layer_id` - selects which encryption layer to rewrap when more than one
    is configured.
  - `:ash_opts` - options passed to `Ash.update/3`.
  - `:action` - blob update action, defaults to `:update_metadata`.

  The selected encryption layer's key manager may implement
  `c:AshStorage.BlobIO.Encryption.KeyManager.rewrap_dek/3` for a direct KMS or
  recipient-wrap operation. If it does not, AshStorage falls back to
  `unwrap_dek/3` followed by `wrap_dek/3`.
  """
  def rewrap(blob, %BlobContext{} = bctx, opts \\ []) when is_list(opts) do
    bctx = BlobContext.put_blob(bctx, blob)
    layer_metadata = Support.layer_metadata_from_blob(blob)

    with {:ok, layer_opts, metadata_entry, index} <-
           select_encryption_layer(bctx, opts, layer_metadata),
         operation = %RewrapOperation{
           bctx: bctx,
           blob: blob,
           layer_id: EncryptionLayer.layer_id(layer_opts),
           layer_metadata: layer_metadata,
           metadata: entry_metadata(metadata_entry),
           opts: opts
         },
         {:ok, operation} <- EncryptionLayer.rewrap(operation, layer_opts) do
      updated_layer_metadata =
        List.replace_at(
          layer_metadata,
          index,
          put_entry_metadata(metadata_entry, operation.metadata)
        )

      metadata = Support.put_layer_metadata(blob.metadata || %{}, updated_layer_metadata)
      ash_opts = Keyword.get(opts, :ash_opts, [])
      action = Keyword.get(opts, :action, :update_metadata)

      Ash.update(blob, %{metadata: metadata}, Keyword.merge(ash_opts, action: action))
    end
  end

  defp select_encryption_layer(%BlobContext{} = bctx, opts, layer_metadata) do
    candidates =
      bctx
      |> Support.layers_for(opts)
      |> Enum.flat_map(&encryption_layer_candidates(&1, layer_metadata))

    case Keyword.fetch(opts, :layer_id) do
      {:ok, layer_id} ->
        find_encryption_layer(candidates, to_string(layer_id))

      :error ->
        case candidates do
          [] ->
            {:error, :encrypted_blob_layer_not_configured}

          [{_layer_id, layer_opts, metadata_entry, index}] ->
            {:ok, layer_opts, metadata_entry, index}

          many ->
            {:error, {:multiple_encryption_layers, Enum.map(many, &elem(&1, 0))}}
        end
    end
  end

  defp encryption_layer_candidates({EncryptionLayer, layer_opts}, layer_metadata)
       when is_list(layer_opts) do
    layer_id = EncryptionLayer.layer_id(layer_opts)

    layer_metadata
    |> Enum.with_index()
    |> Enum.flat_map(fn {metadata_entry, index} ->
      if entry_layer_id(metadata_entry) == layer_id do
        [{layer_id, layer_opts, metadata_entry, index}]
      else
        []
      end
    end)
  end

  defp encryption_layer_candidates(EncryptionLayer, layer_metadata) do
    encryption_layer_candidates({EncryptionLayer, []}, layer_metadata)
  end

  defp encryption_layer_candidates(_layer, _layer_metadata), do: []

  defp find_encryption_layer(candidates, layer_id) do
    case Enum.find(candidates, fn {candidate_id, _opts, _entry, _index} ->
           candidate_id == layer_id
         end) do
      nil ->
        {:error, {:encrypted_blob_layer_not_configured, layer_id}}

      {_candidate_id, layer_opts, metadata_entry, index} ->
        {:ok, layer_opts, metadata_entry, index}
    end
  end

  defp entry_layer_id(%{"layer_id" => layer_id}), do: to_string(layer_id)
  defp entry_layer_id(%{layer_id: layer_id}), do: to_string(layer_id)
  defp entry_layer_id(_entry), do: nil

  defp entry_metadata(%{"metadata" => metadata}) when is_map(metadata), do: metadata
  defp entry_metadata(%{metadata: metadata}) when is_map(metadata), do: metadata
  defp entry_metadata(_entry), do: %{}

  defp put_entry_metadata(%{"metadata" => _metadata} = entry, metadata) do
    Map.put(entry, "metadata", metadata)
  end

  defp put_entry_metadata(%{metadata: _metadata} = entry, metadata) do
    Map.put(entry, :metadata, metadata)
  end

  defp put_entry_metadata(entry, metadata) when is_map(entry) do
    Map.put(entry, "metadata", metadata)
  end
end
