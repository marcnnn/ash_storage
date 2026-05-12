# BlobIO

BlobIO is AshStorage's logical IO boundary between resources/attachments and
storage services. Reads, writes, direct-upload preparation, URL generation,
proxy serving, variants, analyzers, and Oban work all pass through the same
context-aware path instead of each caller reaching into services with its own
state shape.

The boundary adds `AshStorage.BlobIO.BlobContext`, phase-specific operation
structs, ordered layers, persisted layer metadata, blob-aware proxy reads, and
envelope encryption with pluggable key management. Unlayered blobs keep their
current behavior; enable byte-transforming layers only after all web and worker
nodes run BlobIO-capable code.

## Rolling deploy note

Deploy BlobIO-capable code everywhere before enabling byte-transforming layers.
Upgrading the library does not change unlayered blobs, but a layer such as
encryption changes the stored byte representation.

Every web node, proxy route, direct-upload path, variant generator, analyzer,
and Oban worker that may touch newly layered blobs must use BlobIO-aware
read/write paths before those layers are enabled.

## Delivered changes

### Logical IO boundary

`AshStorage.BlobIO` now centralizes logical reads, writes, direct-upload
preparation, and URL generation. Storage services still own the adapter work:
upload, download, delete, direct-upload instructions, and service URLs. BlobIO
owns the context around those calls so shared behavior does not need to be
duplicated in changes, calculations, variants, analyzers, plugs, and workers.

### Blob context and phase operations

`AshStorage.BlobIO.BlobContext` carries resource, attachment, record, blob,
actor, tenant, operation, variant, and analyzer context through the IO path.
Each phase then uses a narrower operation struct, such as
`AshStorage.BlobIO.Reader.Operation` or
`AshStorage.BlobIO.Serving.Operation`. This keeps service adapters small while
giving layers and higher-level features the state they need to make
attachment-aware decisions.

### Layer chains and durable metadata

BlobIO layers are ordered modules configured on the storage DSL, on individual
attachments, or explicitly for handoff paths. Writes persist layer ids,
versions, and durable layer metadata on the blob record; reads use that
metadata to select and order the current runtime layer configuration. This
makes concerns such as encryption, integrity metadata, and serving policy
portable across storage services without turning each service into a custom
application adapter.

See [Layers](layers.md).

### Serving and proxy paths

URL generation now goes through a BlobIO serving phase before falling back to a
service URL or proxy URL. Layers can mark blobs as not servable, force proxy
serving, or adjust serving options before the URL is generated. The proxy can
also run in a blob-aware mode that resolves a blob record and calls
`AshStorage.BlobIO.read/3`, which is required for layers that need persisted
blob metadata.

### Background derivations

Variants and analyzers use BlobIO when reading source blobs and writing derived
blobs. Oban-managed analyzer work can carry optional source context so new
workers can recover the resource and attachment configuration needed for
layered reads while old unlayered work remains readable during a rolling
deploy. If a blob has persisted layer metadata and runtime layer context cannot
be recovered, the worker should fail clearly instead of reading raw service
bytes.

### Application Oban jobs

Application-owned Oban jobs that process AshStorage blobs should treat BlobIO
as the storage boundary. Payloads should carry durable identity, such as a blob
id, resource module or known worker type, attachment name, tenant, and
application-specific output/finalization data. The worker loads the blob,
recovers the attachment definition, builds an `AshStorage.BlobIO.BlobContext`,
and calls `AshStorage.BlobIO.read/3`.

If the job creates stored output, write logical bytes through
`AshStorage.BlobIO.write/3` with a target `BlobContext`, then finalize the
domain relationship through the application's Ash action or workflow. Avoid
passing storage keys, raw service options, plaintext DEKs, or large byte
payloads as the primary Oban interface.

### Envelope encryption

`AshStorage.BlobIO.Layer.Encryption` adds AES-256-GCM envelope encryption as a
normal BlobIO layer. The layer owns byte encryption and persisted envelope
metadata, while key managers own DEK wrapping, unwrapping, and optional
rewrapping. This gives applications one reusable encryption mechanism while
letting them choose Cloak, KMS, tenant-specific keys, recipient wrapping, or
other application-specific key-management policies.

See [Encryption](encryption.md).

## What this enables

BlobIO is useful when a storage concern needs one answer across several entry
points: attachment changes, URL calculations, proxy routes, direct-upload
preparation, variants, analyzers, and Oban jobs. Putting those concerns in the
storage utility avoids application helpers that protect one path while another
path reads raw bytes, exposes a direct URL, or loses per-blob metadata.

Practical examples include:

- **Application envelope encryption:** configured with a layer on the storage
  DSL or attachment; triggered by normal attaches, reads, proxy serves,
  variants, analyzers, and explicit rewrap calls.
- **Proxy-only serving policy:** configured as a serving layer; triggered by
  URL calculations and blob-aware proxy routes.
- **Integrity envelopes:** configured as a layer that writes checksums or
  signatures and verifies them on read; triggered by normal reads and writes.
- **Tenant or domain key namespaces:** configured at the resource or attachment
  level; triggered when writes prepare keys or service options.

These are not all layers. Layers describe ordered logical IO behavior for a
blob. Variants, analyzers, and application workflows can use BlobIO without
becoming layers themselves.
