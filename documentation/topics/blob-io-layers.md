# BlobIO Layers

BlobIO layers are optional modules that participate in the logical file IO
path. They sit above storage services: services still upload, download, delete,
prepare direct uploads, and generate service URLs, while layers can transform
bytes, add durable per-blob metadata, or adjust serving policy before the
service is called.

Use a layer when a concern must consistently apply across more than one IO
entry point. If the behavior only derives another file, use a variant. If it
only inspects an accepted file, use an analyzer. If it only changes one storage
adapter's bucket, headers, or credentials, keep it in service configuration or
a custom service. Layers are for ordered logical blob behavior that needs blob
context and may need durable metadata to read the blob later.

See [BlobIO](blob-io.md) for the broader architecture and rolling-deploy
guidance. See [BlobIO Encryption](blob-io-encryption.md) for the bundled
encryption layer and key-management examples.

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
Operation-level layers are explicit handoffs and should be uncommon; they are
useful for routes or workers that have already resolved the correct layer chain
outside of the DSL.

## Durable metadata

Layer metadata is stored on blob records under
`metadata["ash_storage"]["blob_io"]["layers"]`. Only layer ids, versions, and
durable layer metadata are persisted. Runtime modules, key-manager modules,
vault modules, plaintext keys, raw secrets, credentials, and policy modules
stay in runtime configuration.

Each metadata entry identifies the durable layer application, not merely the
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

Use version values only for metadata contracts that need long-lived stability.
Layer metadata and encryption envelopes qualify because blobs may be read long
after deployment defaults have changed. Short-lived job handoff maps, analyzer
source context, and materialization work descriptors usually should evolve
through optional fields until they become independently durable formats.

## Ordering

Writes run layers in configured order. Reads use the persisted metadata to
select the layers that actually touched the blob, then run those layers in
reverse order so the logical bytes are reconstructed.

For example, a write stack of:

```elixir
[
  MyApp.Storage.NamespaceLayer,
  {AshStorage.BlobIO.Layer.Encryption, layer_id: "document-envelope", ...}
]
```

stores metadata for the layers that participated in the write. A later read
matches those ids against current runtime configuration and runs the read
callbacks from the innermost stored representation back to logical bytes.

If persisted metadata names a layer id that is not configured at read time,
BlobIO returns a structured missing-layer error rather than silently reading
raw service bytes.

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
and reads through the attachment's BlobIO layer configuration. This is the
right shape for layers that need persisted blob metadata, such as encryption.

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

Use staging or future materialization work when the product needs direct
client-to-storage upload ergonomics together with server-side logical write
behavior. In that model, the client uploads to a temporary staging location and
a privileged server worker later writes the canonical blob through BlobIO.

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
- **Access audit hooks:** record read/write/serve decisions. Rich audit may
  eventually need after-operation callbacks, so do not assume every audit
  concern fits the current layer callbacks.

Some storage concerns should remain outside layers. Watermarks, previews,
redactions, thumbnails, transcodes, and document normalization usually produce
new blobs and fit variants or materialization. Malware scanning, OCR, and
classification usually inspect an accepted blob and fit analyzers or
background jobs. Retention and legal hold may belong in resource policies or
service-specific object-lock configuration unless they must participate in the
logical BlobIO path.
