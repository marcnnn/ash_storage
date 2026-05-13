defmodule AshStorage.BlobIOTest do
  use ExUnit.Case, async: false

  alias AshStorage.BlobIO
  alias AshStorage.BlobIO.Encryption, as: BlobEncryption
  alias AshStorage.BlobIO.Encryption.KeyManagers.Cloak, as: CloakKeyManager
  alias AshStorage.BlobIO.Layer.Encryption, as: EncryptionLayer
  alias AshStorage.Info
  alias AshStorage.Service
  alias AshStorage.Test.ConfigurablePost
  alias AshStorage.Test.LayeredPost
  alias AshStorage.Test.Post

  defmodule MetadataLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(_opts), do: "metadata-layer"

    @impl true
    def write(write, opts) do
      send(opts[:pid], {:layer, :write, write.data, write.blob_context.operation})

      {:ok,
       write
       |> AshStorage.BlobIO.Layer.put_metadata(layer_id(opts), %{"format" => "wrapped-prefix"})
       |> Map.put(:data, "wrapped:#{write.data}")}
    end

    @impl true
    def read(read, opts) do
      send(opts[:pid], {:layer, :read, read.data, read.layer_metadata})

      if AshStorage.BlobIO.Layer.metadata(read, layer_id(opts)) != [] do
        {:ok, %{read | data: String.replace_prefix(read.data, "wrapped:", "")}}
      else
        {:ok, read}
      end
    end
  end

  defmodule OrderedLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(opts), do: "ordered-#{opts[:name]}"

    @impl true
    def write(write, opts) do
      name = opts[:name]
      send(opts[:pid], {:layer, :write, name})

      {:ok,
       write
       |> AshStorage.BlobIO.Layer.put_metadata(layer_id(opts), %{"suffix" => to_string(name)})
       |> Map.put(:data, write.data <> to_string(name))}
    end

    @impl true
    def read(read, opts) do
      name = opts[:name]
      send(opts[:pid], {:layer, :read, name})

      {:ok, %{read | data: String.replace_suffix(read.data, to_string(name), "")}}
    end
  end

  defmodule ServingLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(_opts), do: "serving-layer"

    @impl true
    def serving(serving, opts) do
      send(opts[:pid], {:layer, :serving, serving.key})

      {:ok,
       %{
         serving
         | call_opts:
             Keyword.merge(serving.call_opts,
               serve: :proxy,
               proxy_base_url: opts[:proxy_base_url]
             )
       }}
    end
  end

  defmodule DirectUploadLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(_opts), do: "direct-upload-layer"

    @impl true
    def direct_upload(direct_upload, opts) do
      send(opts[:pid], {:layer, :direct_upload, direct_upload.draft.filename})

      draft = %{
        direct_upload.draft
        | filename: "layered-#{direct_upload.draft.filename}"
      }

      {:ok,
       direct_upload
       |> AshStorage.BlobIO.Layer.put_metadata(layer_id(opts), %{"policy" => "adjust-filename"})
       |> Map.put(:draft, draft)}
    end
  end

  defmodule FailingReadLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(_opts), do: "failing-read-layer"

    @impl true
    def read(_read, _opts), do: {:error, :read_layer_failed}
  end

  defmodule CloakTestVault do
    def encrypt(data), do: {:ok, "vault:" <> Base.encode64(data)}

    def decrypt("vault:" <> data), do: Base.decode64(data)
    def decrypt(_data), do: {:error, :invalid_ciphertext}
  end

  defmodule TestKeyManager do
    @behaviour AshStorage.BlobIO.Encryption.KeyManager

    @impl true
    def wrap_dek(dek, write, opts) do
      send(opts[:pid], {:key_manager, :wrap_dek, byte_size(dek), write.blob_context.operation})

      {:ok,
       %{
         "format" => "test",
         "ciphertext" => Base.encode64("wrapped:" <> dek)
       }}
    end

    @impl true
    def unwrap_dek(
          %{"format" => "test", "ciphertext" => ciphertext},
          read,
          opts
        ) do
      send(opts[:pid], {:key_manager, :unwrap_dek, read.blob_context.operation})

      with {:ok, "wrapped:" <> dek} <- Base.decode64(ciphertext) do
        {:ok, dek}
      end
    end
  end

  defmodule PrefixKeyManager do
    @behaviour AshStorage.BlobIO.Encryption.KeyManager

    @impl true
    def wrap_dek(dek, write, opts) do
      prefix = Keyword.fetch!(opts, :prefix)
      send(opts[:pid], {:prefix_key_manager, :wrap_dek, prefix, write.blob_context.operation})

      {:ok,
       %{
         "format" => "prefix",
         "prefix" => prefix,
         "ciphertext" => Base.encode64(prefix <> ":" <> dek)
       }}
    end

    @impl true
    def unwrap_dek(%{"format" => "prefix", "ciphertext" => ciphertext}, read, opts) do
      send(opts[:pid], {:prefix_key_manager, :unwrap_dek, read.blob_context.operation})

      with {:ok, decoded} <- Base.decode64(ciphertext),
           [_prefix, dek] <- :binary.split(decoded, ":") do
        {:ok, dek}
      end
    end
  end

  defmodule OptimizedRewrapKeyManager do
    @behaviour AshStorage.BlobIO.Encryption.KeyManager

    @impl true
    def wrap_dek(dek, write, opts) do
      policy = Keyword.fetch!(opts, :policy)
      send(opts[:pid], {:optimized_key_manager, :wrap_dek, policy, write.blob_context.operation})

      {:ok,
       %{
         "format" => "optimized",
         "policy" => policy,
         "ciphertext" => Base.encode64(dek)
       }}
    end

    @impl true
    def unwrap_dek(%{"format" => "optimized", "ciphertext" => ciphertext}, read, opts) do
      send(opts[:pid], {:optimized_key_manager, :unwrap_dek, read.blob_context.operation})
      Base.decode64(ciphertext)
    end

    @impl true
    def rewrap_dek(%{"format" => "optimized"} = wrapped_dek, operation, opts) do
      policy = Keyword.fetch!(opts, :policy)

      send(
        opts[:pid],
        {:optimized_key_manager, :rewrap_dek, policy, operation.blob_context.operation}
      )

      {:ok, Map.put(wrapped_dek, "policy", policy)}
    end
  end

  defmodule FinalizingKeyManager do
    @behaviour AshStorage.BlobIO.Encryption.KeyManager

    @impl true
    def wrap_dek(dek, write, opts) do
      send(opts[:pid], {:finalizing_key_manager, :wrap_dek, write.blob, byte_size(dek)})

      {:ok,
       %{
         "format" => "external",
         "mode" => "key_grants",
         "subject_kind" => "blob_id"
       }, %{dek: dek, marker: opts[:marker]}}
    end

    @impl true
    def unwrap_dek(_wrapped_dek, _read, _opts), do: {:error, :not_available_in_test}

    @impl true
    def finalize_wrapped_dek(wrapped_dek, operation, opts) do
      send(
        opts[:pid],
        {:finalizing_key_manager, :finalize_wrapped_dek,
         %{
           wrapped_dek: wrapped_dek,
           layer_id: operation.layer_id,
           blob_id: operation.blob.id,
           blob_context_blob_id: operation.blob_context.blob.id,
           blob_key: operation.blob.key,
           draft_key: operation.draft.key,
           service_mod: operation.service.mod,
           metadata_wrapped_dek: operation.metadata["wrapped_dek"],
           handoff_marker: operation.handoff.marker,
           handoff_dek_size: byte_size(operation.handoff.dek)
         }}
      )

      :ok
    end
  end

  defmodule HandoffWithoutFinalizeKeyManager do
    @behaviour AshStorage.BlobIO.Encryption.KeyManager

    @impl true
    def wrap_dek(dek, _write, opts) do
      send(opts[:pid], {:handoff_without_finalize_key_manager, :wrap_dek})
      {:ok, %{"format" => "external"}, dek}
    end

    @impl true
    def unwrap_dek(_wrapped_dek, _read, _opts), do: {:error, :not_available_in_test}
  end

  setup do
    Service.Test.reset!()
    :ok
  end

  defp layer_metadata(metadata) do
    get_in(metadata, ["ash_storage", "blob_io", "layers"])
  end

  test "context projects to service context" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        actor: :actor,
        tenant: "tenant",
        operation: :attach
      )

    service_ctx = BlobIO.BlobContext.to_service_context(bctx, table: :custom)

    assert %Service.Context{} = service_ctx
    assert service_ctx.service_opts == [table: :custom]
    assert service_ctx.resource == Post
    assert service_ctx.attachment == attachment
    assert service_ctx.actor == :actor
    assert service_ctx.tenant == "tenant"
  end

  test "write creates a blob and read returns stored bytes" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("hello world", bctx,
               filename: "hello.txt",
               content_type: "text/plain",
               metadata: %{"source" => "test"}
             )

    assert blob.filename == "hello.txt"
    assert blob.content_type == "text/plain"
    assert blob.byte_size == 11
    assert blob.checksum == Base.encode64(:crypto.hash(:md5, "hello world"))
    assert blob.metadata == %{"source" => "test"}
    assert Service.Test.exists?(blob.key)

    read_bctx = BlobIO.BlobContext.new(blob: blob, operation: :download)

    assert {:ok, "hello world"} = BlobIO.read(blob, read_bctx)
  end

  test "layers can wrap stored bytes and use metadata to unwrap reads" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)
    layers = [{MetadataLayer, pid: self()}]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("logical", bctx,
               filename: "wrapped.txt",
               metadata: %{"source" => "test"},
               layers: layers
             )

    assert_receive {:layer, :write, "logical", :attach}

    assert blob.metadata["source"] == "test"

    assert layer_metadata(blob.metadata) == [
             %{
               "layer_id" => "metadata-layer",
               "version" => 1,
               "metadata" => %{"format" => "wrapped-prefix"}
             }
           ]

    assert {:ok, "wrapped:logical"} =
             Service.Test.download(blob.key, Service.Context.new([]))

    read_bctx = BlobIO.BlobContext.new(blob: blob, operation: :download)

    assert {:ok, "logical"} = BlobIO.read(blob, read_bctx, layers: layers)

    assert_receive {:layer, :read, "wrapped:logical",
                    [
                      %{
                        "layer_id" => "metadata-layer",
                        "version" => 1,
                        "metadata" => %{"format" => "wrapped-prefix"}
                      }
                    ]}
  end

  test "read layers run in reverse order to unwind write layers" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {OrderedLayer, name: :a, pid: self()},
      {OrderedLayer, name: :b, pid: self()}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} = BlobIO.write("data", bctx, filename: "ordered.txt", layers: layers)

    assert_receive {:layer, :write, :a}
    assert_receive {:layer, :write, :b}

    assert {:ok, "dataab"} = Service.Test.download(blob.key, Service.Context.new([]))

    read_bctx = BlobIO.BlobContext.new(blob: blob, operation: :download)
    read_layers = Enum.reverse(layers)

    assert layer_metadata(blob.metadata) == [
             %{
               "layer_id" => "ordered-a",
               "version" => 1,
               "metadata" => %{"suffix" => "a"}
             },
             %{
               "layer_id" => "ordered-b",
               "version" => 1,
               "metadata" => %{"suffix" => "b"}
             }
           ]

    assert {:ok, "data"} = BlobIO.read(blob, read_bctx, layers: read_layers)

    assert_receive {:layer, :read, :b}
    assert_receive {:layer, :read, :a}
  end

  test "layers can be configured on the resource and attachment DSL" do
    {:ok, attachment} = Info.attachment(LayeredPost, :cover_image)

    assert Info.layers_for_attachment(LayeredPost, attachment) == [
             {AshStorage.Test.StaticSuffixLayer, suffix: "-resource"},
             {AshStorage.Test.StaticSuffixLayer, suffix: "-cover"}
           ]

    bctx =
      BlobIO.BlobContext.new(
        resource: LayeredPost,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("data", bctx, filename: "dsl-layer.txt")

    assert {:ok, "data-resource-cover"} = Service.Test.download(blob.key, [])

    read_bctx =
      BlobIO.BlobContext.new(
        resource: LayeredPost,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:ok, "data"} = BlobIO.read(blob, read_bctx)

    assert {:ok, "data"} =
             BlobIO.read_key(blob.key, {Service.Test, []}, BlobIO.BlobContext.new(),
               layers: Info.layers_for_attachment(LayeredPost, attachment)
             )
  end

  test "read layers can be recovered from current resource storage config" do
    previous_config = Application.get_env(:ash_storage, ConfigurablePost, :__missing__)

    on_exit(fn ->
      case previous_config do
        :__missing__ -> Application.delete_env(:ash_storage, ConfigurablePost)
        config -> Application.put_env(:ash_storage, ConfigurablePost, config)
      end
    end)

    Application.put_env(:ash_storage, ConfigurablePost,
      storage: [
        layers: [{OrderedLayer, name: :z, pid: self()}],
        has_one_attached: [
          avatar: [layers: [{OrderedLayer, name: :a, pid: self()}]]
        ]
      ]
    )

    {:ok, attachment} = Info.attachment(ConfigurablePost, :avatar)

    bctx =
      BlobIO.BlobContext.new(
        resource: ConfigurablePost,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} = BlobIO.write("data", bctx, filename: "context-layer.txt")
    assert_receive {:layer, :write, :z}
    assert_receive {:layer, :write, :a}
    assert {:ok, "dataza"} = Service.Test.download(blob.key, [])

    read_bctx =
      BlobIO.BlobContext.new(
        resource: ConfigurablePost,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:ok, "data"} = BlobIO.read(blob, read_bctx)
    assert_receive {:layer, :read, :a}
    assert_receive {:layer, :read, :z}
  end

  test "encryption layer envelope-encrypts writes and decrypts reads with Cloak key manager" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {CloakKeyManager, vault: CloakTestVault}, layer_id: "test-vault"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("secret data", bctx,
               filename: "encrypted.txt",
               layers: layers
             )

    assert [
             %{
               "layer_id" => "test-vault",
               "version" => 1,
               "metadata" => metadata
             }
           ] = layer_metadata(blob.metadata)

    assert {:ok, stored_data} = Service.Test.download(blob.key, Service.Context.new([]))
    assert stored_data != "secret data"

    assert metadata["format"] == "aes-256-gcm"
    assert {:ok, iv} = Base.decode64(metadata["iv"])
    assert {:ok, tag} = Base.decode64(metadata["tag"])
    assert %{"format" => "cloak", "ciphertext" => wrapped_dek} = metadata["wrapped_dek"]
    assert {:ok, wrapped_dek} = Base.decode64(wrapped_dek)
    assert byte_size(iv) == 12
    assert byte_size(tag) == 16
    assert String.starts_with?(wrapped_dek, "vault:")

    read_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:ok, "secret data"} = BlobIO.read(blob, read_bctx, layers: layers)
  end

  test "encryption layer delegates key management to configured key manager" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer, key_manager: {TestKeyManager, pid: self()}, layer_id: "test-manager"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("generic key management", bctx,
               filename: "generic-encrypted.txt",
               layers: layers
             )

    assert_receive {:key_manager, :wrap_dek, 32, :attach}

    assert [
             %{
               "layer_id" => "test-manager",
               "metadata" => %{
                 "format" => "aes-256-gcm",
                 "wrapped_dek" => %{"format" => "test"}
               }
             }
           ] = layer_metadata(blob.metadata)

    read_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:ok, "generic key management"} = BlobIO.read(blob, read_bctx, layers: layers)
    assert_receive {:key_manager, :unwrap_dek, :download}
  end

  test "encryption layer finalizes wrapped DEK metadata after blob creation" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {FinalizingKeyManager, pid: self(), marker: :initial_grant},
       layer_id: "external-envelope"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("external envelope", bctx,
               filename: "external-envelope.txt",
               layers: layers
             )

    assert_receive {:finalizing_key_manager, :wrap_dek, nil, 32}

    assert_receive {:finalizing_key_manager, :finalize_wrapped_dek,
                    %{
                      wrapped_dek: %{
                        "format" => "external",
                        "mode" => "key_grants",
                        "subject_kind" => "blob_id"
                      },
                      layer_id: "external-envelope",
                      blob_id: blob_id,
                      blob_context_blob_id: blob_context_blob_id,
                      blob_key: blob_key,
                      draft_key: draft_key,
                      service_mod: Service.Test,
                      metadata_wrapped_dek: %{"format" => "external"},
                      handoff_marker: :initial_grant,
                      handoff_dek_size: 32
                    }}

    assert blob_id == blob.id
    assert blob_context_blob_id == blob.id
    assert blob_key == blob.key
    assert draft_key == blob.key

    assert [
             %{
               "layer_id" => "external-envelope",
               "metadata" => %{
                 "format" => "aes-256-gcm",
                 "wrapped_dek" => %{
                   "format" => "external",
                   "mode" => "key_grants",
                   "subject_kind" => "blob_id"
                 }
               }
             }
           ] = layer_metadata(blob.metadata)
  end

  test "encryption layer rejects handoff returns without a finalization callback" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {HandoffWithoutFinalizeKeyManager, pid: self()}, layer_id: "missing-finalize"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:error,
            {:invalid_encryption_key_manager, HandoffWithoutFinalizeKeyManager,
             :finalize_wrapped_dek}} =
             BlobIO.write("missing finalization", bctx,
               filename: "missing-finalization.txt",
               layers: layers
             )

    assert_receive {:handoff_without_finalize_key_manager, :wrap_dek}
  end

  test "encryption rewrap updates wrapped DEK metadata without rewriting bytes" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    old_layers = [
      {EncryptionLayer,
       key_manager: {PrefixKeyManager, pid: self(), prefix: "old"}, layer_id: "rewrap"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("rewrap me", bctx,
               filename: "rewrap.txt",
               layers: old_layers
             )

    assert_receive {:prefix_key_manager, :wrap_dek, "old", :attach}
    assert {:ok, stored_before} = Service.Test.download(blob.key, Service.Context.new([]))

    new_layers = [
      {EncryptionLayer,
       key_manager: {PrefixKeyManager, pid: self(), prefix: "new"}, layer_id: "rewrap"}
    ]

    rewrap_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :rewrap
      )

    assert {:ok, updated_blob} = BlobEncryption.rewrap(blob, rewrap_bctx, layers: new_layers)

    assert_receive {:prefix_key_manager, :unwrap_dek, :rewrap}
    assert_receive {:prefix_key_manager, :wrap_dek, "new", :rewrap}
    assert {:ok, ^stored_before} = Service.Test.download(blob.key, Service.Context.new([]))

    assert [
             %{
               "layer_id" => "rewrap",
               "metadata" => %{
                 "wrapped_dek" => %{"format" => "prefix", "prefix" => "new"}
               }
             }
           ] = layer_metadata(updated_blob.metadata)

    read_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: updated_blob,
        operation: :download
      )

    assert {:ok, "rewrap me"} = BlobIO.read(updated_blob, read_bctx, layers: new_layers)
  end

  test "encryption rewrap uses key manager optimized rewrap callback when available" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    old_layers = [
      {EncryptionLayer,
       key_manager: {OptimizedRewrapKeyManager, pid: self(), policy: "old"},
       layer_id: "optimized-rewrap"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("optimized rewrap", bctx,
               filename: "optimized-rewrap.txt",
               layers: old_layers
             )

    assert_receive {:optimized_key_manager, :wrap_dek, "old", :attach}

    new_layers = [
      {EncryptionLayer,
       key_manager: {OptimizedRewrapKeyManager, pid: self(), policy: "new"},
       layer_id: "optimized-rewrap"}
    ]

    rewrap_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :rewrap
      )

    assert {:ok, updated_blob} = BlobEncryption.rewrap(blob, rewrap_bctx, layers: new_layers)

    assert_receive {:optimized_key_manager, :rewrap_dek, "new", :rewrap}
    refute_received {:optimized_key_manager, :unwrap_dek, _operation}

    assert [
             %{
               "layer_id" => "optimized-rewrap",
               "metadata" => %{
                 "wrapped_dek" => %{"format" => "optimized", "policy" => "new"}
               }
             }
           ] = layer_metadata(updated_blob.metadata)
  end

  test "encryption layer rejects key reads without blob metadata" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {CloakKeyManager, vault: CloakTestVault}, layer_id: "test-vault"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("proxied secret", bctx,
               filename: "proxied-encrypted.txt",
               layers: layers
             )

    read_bctx = BlobIO.BlobContext.new(operation: :serve)

    assert {:error, {:missing_encryption_layer_metadata, "test-vault"}} =
             BlobIO.read_key(blob.key, {Service.Test, []}, read_bctx, layers: layers)
  end

  test "encryption layer serves through proxy URLs" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {CloakKeyManager, vault: CloakTestVault}, layer_id: "test-vault"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} =
             BlobIO.write("secret data", bctx,
               filename: "encrypted-photo.jpg",
               layers: layers
             )

    serve_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :serve
      )

    assert BlobIO.url(blob, serve_bctx, layers: layers) == nil

    proxy_layers = [
      {EncryptionLayer,
       key_manager: {CloakKeyManager, vault: CloakTestVault},
       layer_id: "test-vault",
       proxy_base_url: "/encrypted/storage"}
    ]

    expected_url = "/encrypted/storage/#{blob.key}"

    assert {:proxy_url, ^expected_url} =
             BlobIO.serving_strategy(blob, serve_bctx, layers: proxy_layers)

    assert BlobIO.url(blob, serve_bctx, layers: proxy_layers) == expected_url
  end

  test "encryption layer rejects direct upload preparation" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    layers = [
      {EncryptionLayer,
       key_manager: {CloakKeyManager, vault: CloakTestVault}, layer_id: "test-vault"}
    ]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :direct_upload
      )

    assert {:error, :encryption_layer_does_not_support_direct_upload} =
             BlobIO.prepare_direct_upload(bctx,
               filename: "encrypted-direct.jpg",
               layers: layers
             )
  end

  test "read returns an error when persisted layer metadata cannot be matched" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)
    layers = [{OrderedLayer, name: :missing, pid: self()}]

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} = BlobIO.write("data", bctx, filename: "missing-layer.txt", layers: layers)
    assert_receive {:layer, :write, :missing}

    read_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:error, {:missing_blob_io_layer, "ordered-missing"}} =
             BlobIO.read(blob, read_bctx)
  end

  test "read returns layer callback errors unchanged" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    assert {:ok, blob} = BlobIO.write("data", bctx, filename: "failing-read-layer.txt")

    read_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :download
      )

    assert {:error, :read_layer_failed} =
             BlobIO.read(blob, read_bctx, layers: [FailingReadLayer])
  end

  test "serving_strategy returns the service URL strategy" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    {:ok, blob} = BlobIO.write("data", bctx, filename: "photo.jpg")

    serve_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :serve
      )

    assert {:service_url, "http://test.local/storage/" <> _} =
             BlobIO.serving_strategy(blob, serve_bctx)

    assert BlobIO.url(blob, serve_bctx) == "http://test.local/storage/#{blob.key}"
  end

  test "serving_strategy can return a proxy URL strategy" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    {:ok, blob} = BlobIO.write("data", bctx, filename: "photo.jpg")

    serve_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :serve
      )

    opts = [serve: :proxy, proxy_base_url: "/proxy/storage/"]
    expected_url = "/proxy/storage/#{blob.key}"

    assert {:proxy_url, ^expected_url} = BlobIO.serving_strategy(blob, serve_bctx, opts)

    assert BlobIO.url(blob, serve_bctx, opts) == expected_url
  end

  test "serving layers can select the proxy strategy" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    {:ok, blob} = BlobIO.write("data", bctx, filename: "photo.jpg")

    serve_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :serve
      )

    layers = [{ServingLayer, pid: self(), proxy_base_url: "/layered/proxy"}]

    assert BlobIO.url(blob, serve_bctx, layers: layers) == "/layered/proxy/#{blob.key}"

    assert_receive {:layer, :serving, key}
    assert key == blob.key
  end

  test "proxy URL strategy can sign proxy URLs" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :attach
      )

    {:ok, blob} = BlobIO.write("data", bctx, filename: "photo.jpg")

    serve_bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        blob: blob,
        operation: :serve
      )

    url =
      BlobIO.url(blob, serve_bctx,
        serve: :proxy,
        proxy_base_url: "/proxy/storage",
        proxy_secret: "proxy-secret",
        expires_in: 300,
        disposition: "attachment",
        filename: "photo.jpg"
      )

    assert %URI{path: "/proxy/storage/" <> key, query: query} = URI.parse(url)
    assert key == blob.key

    params = URI.decode_query(query)
    expires_at = String.to_integer(params["expires"])

    assert params["token"] == AshStorage.Token.sign("proxy-secret", blob.key, expires_at)
    assert params["disposition"] == "attachment"
    assert params["filename"] == "photo.jpg"
  end

  test "prepare_direct_upload creates a pending blob and upload info" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :direct_upload
      )

    assert {:ok, result} =
             BlobIO.prepare_direct_upload(bctx,
               filename: "photo.jpg",
               content_type: "image/jpeg",
               byte_size: 123
             )

    assert result.blob.filename == "photo.jpg"
    assert result.blob.content_type == "image/jpeg"
    assert result.blob.byte_size == 123
    assert result.url == "http://test.local/storage/direct/#{result.blob.key}"
  end

  test "direct upload layers can adjust blob metadata before upload info is prepared" do
    {:ok, attachment} = Info.attachment(Post, :cover_image)

    bctx =
      BlobIO.BlobContext.new(
        resource: Post,
        attachment: attachment,
        operation: :direct_upload
      )

    layers = [{DirectUploadLayer, pid: self()}]

    assert {:ok, result} =
             BlobIO.prepare_direct_upload(bctx,
               filename: "photo.jpg",
               content_type: "image/jpeg",
               layers: layers
             )

    assert result.blob.filename == "layered-photo.jpg"

    assert layer_metadata(result.blob.metadata) == [
             %{
               "layer_id" => "direct-upload-layer",
               "version" => 1,
               "metadata" => %{"policy" => "adjust-filename"}
             }
           ]

    assert_receive {:layer, :direct_upload, "photo.jpg"}
  end
end
