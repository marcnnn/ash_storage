defmodule AshStorage.BlobIO.Layer.Encryption do
  @moduledoc """
  BlobIO layer for envelope-encrypting stored bytes.

  This layer owns the blob encryption mechanics: it generates a random data
  encryption key (DEK), encrypts logical bytes with AES-256-GCM before upload,
  persists AEAD metadata on the blob, and decrypts raw service bytes back into
  logical bytes after download. In a stack with multiple layers, encryption
  follows normal layer ordering: it wraps whatever earlier write layers
  produced, and it unwraps before those layers run on read.

  Key management is delegated to a configured key manager. The key manager wraps
  the generated DEK into durable metadata on write, or into a descriptor for an
  external envelope, and unwraps that metadata on read. This lets applications
  share the same BlobIO encryption mechanics while choosing different
  key-management policies.

      storage do
        service {AshStorage.Service.S3, bucket: "private-blobs"}

        layers [
          {AshStorage.BlobIO.Layer.Encryption,
           layer_id: "primary-blob-vault",
           key_manager: {AshStorage.BlobIO.Encryption.KeyManagers.Cloak,
                         vault: MyApp.Vault},
           proxy_base_url: "/storage"}
        ]
      end

  A stable `:layer_id` is recommended. Blob records persist layer ids and
  metadata, not key-manager modules, vault modules, plaintext keys, or raw
  secrets. Keeping the id stable lets you rename modules or rotate runtime
  configuration without making existing blobs unreadable.

  Because reads need the wrapped DEK from blob metadata, key-only reads through
  `AshStorage.BlobIO.read_key/4` cannot decrypt this layer. Use
  `AshStorage.BlobIO.read/3`, or point `:proxy_base_url` at an application route
  that resolves the blob and reads through BlobIO.

  Direct uploads are not supported by this layer because server-side encryption
  requires the server to see the bytes before they reach storage.

  See the `Encryption` guide for key-manager examples and
  application-driven DEK rewraps.
  """

  @behaviour AshStorage.BlobIO.Layer

  alias AshStorage.BlobIO.DirectUploads
  alias AshStorage.BlobIO.Encryption.RewrapOperation
  alias AshStorage.BlobIO.Encryption.WriteFinalization
  alias AshStorage.BlobIO.Layer
  alias AshStorage.BlobIO.Operation.{BlobDraft, ServiceState}
  alias AshStorage.BlobIO.Reader
  alias AshStorage.BlobIO.Serving
  alias AshStorage.BlobIO.Writer

  @algorithm "aes-256-gcm"
  @dek_bytes 32
  @iv_bytes 12
  @aad <<>>

  @serving_opts [:proxy_base_url, :proxy_secret, :secret, :expires_in, :disposition, :filename]

  @impl true
  def layer_id(opts) do
    opts
    |> Keyword.get(:layer_id, "encryption")
    |> to_string()
  end

  @impl true
  def write(%Writer.Operation{} = write, opts) do
    dek = :crypto.strong_rand_bytes(@dek_bytes)
    iv = :crypto.strong_rand_bytes(@iv_bytes)
    {encrypted_data, tag} = encrypt_data(write.data, dek, iv)

    with {:ok, key_manager, key_manager_opts} <- fetch_key_manager(opts),
         {:ok, wrapped_dek, finalization} <- wrap_dek(key_manager, dek, write, key_manager_opts) do
      metadata = metadata(opts, iv, tag, wrapped_dek)

      {:ok,
       write
       |> Layer.put_metadata(layer_id(opts), metadata)
       |> maybe_put_write_finalization(
         opts,
         key_manager,
         key_manager_opts,
         metadata,
         wrapped_dek,
         finalization
       )
       |> Map.put(:data, encrypted_data)}
    end
  end

  @impl true
  def write_finalized(%Writer.Operation{} = write, opts) do
    layer_id = layer_id(opts)

    write
    |> Layer.write_finalizations(layer_id)
    |> Enum.reduce_while({:ok, write}, fn finalization, {:ok, write} ->
      case finalize_write(finalization, write, layer_id) do
        :ok -> {:cont, {:ok, write}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @impl true
  def read(%Reader.Operation{} = read, opts) do
    with {:ok, metadata} <- fetch_layer_metadata(read, opts),
         {:ok, iv} <- decode_metadata(metadata, "iv"),
         {:ok, tag} <- decode_metadata(metadata, "tag"),
         {:ok, wrapped_dek} <- fetch_wrapped_dek(metadata),
         {:ok, key_manager, key_manager_opts} <- fetch_key_manager(opts),
         {:ok, dek} <- unwrap_dek(key_manager, wrapped_dek, read, key_manager_opts),
         {:ok, decrypted_data} <- decrypt_data(read.data, dek, iv, tag) do
      {:ok, %{read | data: decrypted_data}}
    end
  end

  @impl true
  def serving(%Serving.Operation{} = serving, opts) do
    serving_opts =
      opts
      |> Keyword.take(@serving_opts)
      |> Keyword.merge(serving.call_opts)

    case Keyword.fetch(serving_opts, :proxy_base_url) do
      {:ok, base_url} when is_binary(base_url) ->
        {:ok, %{serving | call_opts: Keyword.put(serving_opts, :serve, :proxy), strategy: nil}}

      _missing_or_invalid ->
        {:ok, %{serving | strategy: :not_servable}}
    end
  end

  @impl true
  def direct_upload(%DirectUploads.Operation{}, _opts) do
    {:error, :encryption_layer_does_not_support_direct_upload}
  end

  @doc false
  def rewrap(%RewrapOperation{} = operation, opts) do
    with {:ok, wrapped_dek} <- fetch_wrapped_dek(operation.metadata),
         {:ok, key_manager, key_manager_opts} <- fetch_key_manager(opts),
         {:ok, wrapped_dek} <- rewrap_dek(key_manager, wrapped_dek, operation, key_manager_opts) do
      {:ok, %{operation | metadata: Map.put(operation.metadata, "wrapped_dek", wrapped_dek)}}
    end
  end

  defp encrypt_data(data, dek, iv) do
    :crypto.crypto_one_time_aead(:aes_256_gcm, dek, iv, data, @aad, true)
  end

  defp decrypt_data(data, dek, iv, tag) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, dek, iv, data, @aad, tag, false) do
      decrypted_data when is_binary(decrypted_data) -> {:ok, decrypted_data}
      :error -> {:error, :encryption_layer_decryption_failed}
    end
  end

  defp metadata(opts, iv, tag, wrapped_dek) do
    opts
    |> Keyword.get(:metadata, %{})
    |> ensure_metadata_map()
    |> Map.merge(%{
      "format" => @algorithm,
      "iv" => Base.encode64(iv),
      "tag" => Base.encode64(tag),
      "wrapped_dek" => wrapped_dek
    })
  end

  defp fetch_layer_metadata(%Reader.Operation{} = read, opts) do
    case Layer.metadata(read, layer_id(opts)) do
      [%{"metadata" => metadata} | _] when is_map(metadata) ->
        {:ok, metadata}

      [%{metadata: metadata} | _] when is_map(metadata) ->
        {:ok, metadata}

      [] ->
        {:error, {:missing_encryption_layer_metadata, layer_id(opts)}}
    end
  end

  defp decode_metadata(metadata, key) do
    case Map.fetch(metadata, key) do
      {:ok, value} when is_binary(value) ->
        decode_base64(value, key)

      _missing_or_invalid ->
        {:error, {:invalid_encryption_layer_metadata, key}}
    end
  end

  defp fetch_wrapped_dek(metadata) do
    case Map.fetch(metadata, "wrapped_dek") do
      {:ok, wrapped_dek} when is_map(wrapped_dek) ->
        {:ok, wrapped_dek}

      _missing_or_invalid ->
        {:error, {:invalid_encryption_layer_metadata, "wrapped_dek"}}
    end
  end

  defp decode_base64(value, key) do
    case Base.decode64(value) do
      {:ok, decoded} -> {:ok, decoded}
      :error -> {:error, {:invalid_encryption_layer_metadata, key}}
    end
  end

  defp fetch_key_manager(opts) do
    case Keyword.fetch(opts, :key_manager) do
      {:ok, {module, key_manager_opts}} when is_atom(module) and is_list(key_manager_opts) ->
        {:ok, module, Keyword.merge(opts, key_manager_opts)}

      {:ok, module} when is_atom(module) ->
        {:ok, module, opts}

      {:ok, other} ->
        {:error, {:invalid_encryption_key_manager, other}}

      :error ->
        {:error, :encryption_key_manager_required}
    end
  end

  defp maybe_put_write_finalization(
         write,
         _opts,
         _key_manager,
         _key_manager_opts,
         _metadata,
         _wrapped_dek,
         :none
       ) do
    write
  end

  defp maybe_put_write_finalization(
         write,
         opts,
         key_manager,
         key_manager_opts,
         metadata,
         wrapped_dek,
         {:handoff, handoff}
       ) do
    state = %{
      key_manager: key_manager,
      key_manager_opts: key_manager_opts,
      metadata: metadata,
      wrapped_dek: wrapped_dek,
      handoff: handoff
    }

    Layer.put_write_finalization(write, layer_id(opts), state)
  end

  defp finalize_write(
         %{state: %{key_manager: key_manager, key_manager_opts: key_manager_opts} = state},
         %Writer.Operation{} = write,
         layer_id
       ) do
    operation = %WriteFinalization{
      blob_context: write.blob_context,
      blob: write.blob,
      layer_id: layer_id,
      metadata: state.metadata,
      handoff: state.handoff,
      draft: write.draft,
      service: write.service,
      layer_metadata: write.layer_metadata,
      call_opts: write.call_opts
    }

    finalize_wrapped_dek(key_manager, state.wrapped_dek, operation, key_manager_opts)
  end

  defp finalize_write(_finalization, _write, _layer_id), do: :ok

  defp wrap_dek(key_manager, dek, %Writer.Operation{} = write, opts) do
    if Code.ensure_loaded?(key_manager) and function_exported?(key_manager, :wrap_dek, 3) do
      normalize_wrap_dek(key_manager.wrap_dek(dek, write, opts), key_manager)
    else
      {:error, {:invalid_encryption_key_manager, key_manager, :wrap_dek}}
    end
  rescue
    exception -> {:error, {:encryption_key_manager_exception, key_manager, :wrap_dek, exception}}
  end

  defp unwrap_dek(key_manager, wrapped_dek, %Reader.Operation{} = read, opts) do
    if Code.ensure_loaded?(key_manager) and function_exported?(key_manager, :unwrap_dek, 3) do
      normalize_unwrapped_dek(key_manager.unwrap_dek(wrapped_dek, read, opts), key_manager)
    else
      {:error, {:invalid_encryption_key_manager, key_manager, :unwrap_dek}}
    end
  rescue
    exception ->
      {:error, {:encryption_key_manager_exception, key_manager, :unwrap_dek, exception}}
  end

  defp rewrap_dek(key_manager, wrapped_dek, %RewrapOperation{} = operation, opts) do
    if Code.ensure_loaded?(key_manager) and function_exported?(key_manager, :rewrap_dek, 3) do
      normalize_wrapped_dek(
        key_manager.rewrap_dek(wrapped_dek, operation, opts),
        key_manager,
        :rewrap_dek
      )
    else
      fallback_rewrap_dek(key_manager, wrapped_dek, operation, opts)
    end
  rescue
    exception ->
      {:error, {:encryption_key_manager_exception, key_manager, :rewrap_dek, exception}}
  end

  defp finalize_wrapped_dek(key_manager, wrapped_dek, %WriteFinalization{} = operation, opts) do
    if Code.ensure_loaded?(key_manager) and
         function_exported?(key_manager, :finalize_wrapped_dek, 3) do
      normalize_finalized_dek(
        key_manager.finalize_wrapped_dek(wrapped_dek, operation, opts),
        key_manager
      )
    else
      {:error, {:invalid_encryption_key_manager, key_manager, :finalize_wrapped_dek}}
    end
  rescue
    exception ->
      {:error, {:encryption_key_manager_exception, key_manager, :finalize_wrapped_dek, exception}}
  end

  defp fallback_rewrap_dek(key_manager, wrapped_dek, %RewrapOperation{} = operation, opts) do
    read = %Reader.Operation{
      blob_context: operation.blob_context,
      blob: operation.blob,
      key: operation.blob.key,
      service: %ServiceState{mod: operation.blob.service_name},
      layer_metadata: operation.layer_metadata,
      call_opts: operation.call_opts
    }

    write = %Writer.Operation{
      blob_context: operation.blob_context,
      blob: operation.blob,
      draft: blob_draft(operation.blob),
      service: %ServiceState{mod: operation.blob.service_name},
      layer_metadata: operation.layer_metadata,
      call_opts: operation.call_opts
    }

    with {:ok, dek} <- unwrap_dek(key_manager, wrapped_dek, read, opts),
         {:ok, wrapped_dek, finalization} <- wrap_dek(key_manager, dek, write, opts) do
      case finalization do
        :none ->
          {:ok, wrapped_dek}

        {:handoff, _handoff} ->
          {:error, {:encryption_key_manager_rewrap_requires_finalize, key_manager}}
      end
    end
  end

  defp blob_draft(blob) do
    %BlobDraft{
      key: blob.key,
      filename: blob.filename,
      content_type: blob.content_type,
      checksum: blob.checksum,
      byte_size: blob.byte_size,
      metadata: blob.metadata || %{}
    }
  end

  defp normalize_wrap_dek({:ok, wrapped_dek}, _key_manager) when is_map(wrapped_dek) do
    {:ok, wrapped_dek, :none}
  end

  defp normalize_wrap_dek({:ok, wrapped_dek, handoff}, _key_manager) when is_map(wrapped_dek) do
    {:ok, wrapped_dek, {:handoff, handoff}}
  end

  defp normalize_wrap_dek({:error, _reason} = error, _key_manager), do: error

  defp normalize_wrap_dek(other, key_manager) do
    {:error, {:invalid_encryption_key_manager_return, key_manager, :wrap_dek, other}}
  end

  defp normalize_wrapped_dek({:ok, wrapped_dek}, _key_manager, _callback)
       when is_map(wrapped_dek) do
    {:ok, wrapped_dek}
  end

  defp normalize_wrapped_dek({:error, _reason} = error, _key_manager, _callback), do: error

  defp normalize_wrapped_dek(other, key_manager, callback) do
    {:error, {:invalid_encryption_key_manager_return, key_manager, callback, other}}
  end

  defp normalize_unwrapped_dek({:ok, dek}, _key_manager) when is_binary(dek), do: {:ok, dek}
  defp normalize_unwrapped_dek({:error, _reason} = error, _key_manager), do: error

  defp normalize_unwrapped_dek(other, key_manager) do
    {:error, {:invalid_encryption_key_manager_return, key_manager, :unwrap_dek, other}}
  end

  defp normalize_finalized_dek(:ok, _key_manager), do: :ok
  defp normalize_finalized_dek({:error, _reason} = error, _key_manager), do: error

  defp normalize_finalized_dek(other, key_manager) do
    {:error, {:invalid_encryption_key_manager_return, key_manager, :finalize_wrapped_dek, other}}
  end

  defp ensure_metadata_map(metadata) when is_map(metadata), do: metadata
  defp ensure_metadata_map(_metadata), do: %{}
end
