# Layers

Layers are optional modules in AshStorage's logical file IO path. They are
implemented through BlobIO and run above storage services: services still
upload, download, delete, prepare direct uploads, and generate service URLs,
while layers can transform bytes, persist per-blob metadata, or adjust serving
policy before the service is called.

Use a layer when a concern must apply consistently across more than one IO
entry point and may need blob context or durable metadata. Use a variant for
derived files, an analyzer for accepted-file inspection, and service
configuration or a custom service for adapter-specific buckets, headers, or
credentials.

See [BlobIO](blob-io.md) for the broader architecture and rolling-deploy
guidance. See [Encryption](encryption.md) for the bundled encryption layer and
key-management examples.

## Configuration

Configure layers with `:layers` on the storage DSL, on an attachment, or as an
explicit per-call handoff for raw key-based operations:

```elixir
storage do
  service {AshStorage.Service.S3, bucket: "private-blobs"}

  layers [
    {MyApp.Storage.TenantNamespace, source: :tenant_id},
    {MyApp.Storage.AuditBlobAccess, category: :default}
  ]

  has_one_attached :document,
    layers: [
      {MyApp.Storage.ProxyOnlyServing, disposition: :attachment}
    ]
end
```

Resource-level layers apply first and attachment-level layers apply second.
Operation-level layers are explicit handoffs for routes or workers that have
already resolved the correct layer chain outside of the DSL.

## Durable metadata

Layer metadata is stored on blob records under
`metadata["ash_storage"]["blob_io"]["layers"]`. Only layer ids, versions, and
durable layer metadata are persisted. Runtime modules, key-manager modules,
vault modules, plaintext keys, raw secrets, credentials, and policy modules
stay in runtime configuration.

Each metadata entry identifies the durable layer identity, not just the
module currently configured to implement it:

```elixir
%{
  "layer_id" => "primary-blob-vault",
  "version" => 1,
  "metadata" => %{
    "format" => "aes-256-gcm",
    "wrapped_dek" => %{"format" => "cloak", "ciphertext" => "..."}
  }
}
```

Use stable layer ids. Existing blobs use persisted layer ids to find the
runtime layer modules and options that can interpret their metadata. That lets
applications rename modules, change default options, rotate key-manager policy,
or split resource-level and attachment-level configuration without making older
blobs unreadable.

Use version values for metadata contracts that must survive deployments, such
as layer metadata and encryption envelopes. Short-lived job or call handoff
maps should usually evolve through optional fields unless they become durable
formats.

## Ordering

Writes run layers in configured order. Reads use the persisted metadata to
select the layers that actually touched the blob, then run those layers in
reverse order so the logical bytes are reconstructed.

Think of the layer stack as wrapping bytes on write and unwrapping them on
read:

```text
write: logical bytes -> layer A -> layer B -> stored service bytes
read:  stored service bytes -> layer B -> layer A -> logical bytes
```

The last write layer is closest to the bytes stored by the service. The first
configured layer is the outermost logical concern once bytes have been read
back.

For example, a write stack of:

```elixir
[
  MyApp.Storage.NamespaceLayer,
  {AshStorage.BlobIO.Layer.Encryption, layer_id: "document-envelope", ...}
]
```

first lets `NamespaceLayer` adjust the write, then encrypts the result before
upload. A later read matches those ids against current runtime configuration,
decrypts first, then runs `NamespaceLayer.read/2` to reconstruct logical bytes.

If persisted metadata names a layer id that is not configured at read time,
BlobIO returns a structured missing-layer error rather than silently reading
raw service bytes.

## Write finalization

The write phase has an optional post-create hook. A layer can store
runtime-only state while transforming a write, then implement
`write_finalized/2` to observe the completed write after the service upload and
blob row creation.

Write finalization follows configured write order. It is not part of read
unwrapping; it is a post-create lifecycle hook for write-side side effects.

Use this for work that needs the created blob id but should still live inside
the logical BlobIO path, such as an encryption key manager creating external
envelope or grant rows. The finalization state is not persisted in blob
metadata and may contain sensitive material, so layers should keep it narrow
and avoid logging it.

## Serving

Serving is a BlobIO phase. Layers can mark a blob as not servable, force proxy
serving, or adjust serving options before AshStorage chooses between a service
URL and a proxy URL.

Configure a blob-aware proxy by pointing the plug at the host resource and
attachment:

```elixir
forward "/storage", AshStorage.Plug.Proxy,
  resource: MyApp.Post,
  attachment: :document
```

The proxy resolves the blob by key, uses the blob's stored service metadata,
and reads through the attachment's BlobIO layer configuration. Use this shape
for layers that need persisted blob metadata, such as encryption.

If a proxy route does not map cleanly to a single attachment, configure
`:blob_resource` and pass the resolved `:layers` explicitly.

## Key-only handoffs

Key-only operations such as `AshStorage.BlobIO.read_key/4` and generic proxy
routes do not have enough information to rediscover attachment configuration.
Pass the resolved layer chain explicitly to those paths.

If a layer also needs persisted layer metadata, use a blob-aware path that
resolves the blob record and calls `AshStorage.BlobIO.read/3`. A raw key alone
cannot provide metadata such as an encryption envelope.

## Direct uploads

Direct uploads are layer-aware, but not every layer can support them. A layer
that needs the server to inspect or transform bytes may reject direct-upload
preparation with a clear error.

Use an application-owned staging workflow when the product needs
client-to-storage upload ergonomics together with server-side logical write
behavior. In that model, the client uploads to a temporary location and a
privileged server worker later writes the canonical blob through BlobIO.

## Common layer families

- **Envelope encryption:** bidirectional byte transformation with durable
  envelope metadata. This is bundled as
  `AshStorage.BlobIO.Layer.Encryption`.
- **Serving policy:** force proxy serving, reject URLs for protected blobs, or
  apply disposition defaults.
- **Integrity metadata:** write and verify checksums, signatures, expected byte
  sizes, or content hashes independent of service-specific ETags.
- **Tenant or domain namespace:** derive object key namespaces or service
  options from resource context when that behavior must be consistent across
  attachments and services.
- **Access audit hooks:** record read, write, direct-upload, or serving
  decisions when those decisions happen inside the BlobIO path.

Some storage concerns should remain outside layers. Watermarks, previews,
redactions, thumbnails, transcodes, and document normalization usually produce
new blobs and fit variants or application-owned jobs. Malware scanning, OCR,
and classification usually inspect an accepted blob and fit analyzers or
background jobs. Retention and legal hold usually belong in resource policies
or service-specific object-lock configuration unless they must participate in
the logical BlobIO path.
