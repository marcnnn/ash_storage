# BlobIO

BlobIO is AshStorage's logical IO boundary between resources/attachments and
storage services. It moves file reads, writes, direct-upload preparation, URL
generation, proxy serving, variants, analyzers, and Oban work through a shared
context-aware path instead of letting each caller talk to services with its own
local state shape. That shared path adds `AshStorage.BlobIO.BlobContext`,
phase-specific operation structs, ordered layers, persisted layer metadata,
blob-aware proxy reads, and envelope encryption with pluggable key management.
Unlayered blobs continue to read and write normally; byte-transforming layers
should be enabled only after all web and worker nodes are running
BlobIO-capable code.

## Rolling deploy note

Deploy BlobIO-capable code everywhere before enabling byte-transforming layers
on any resource or attachment. The dormant library upgrade can read old blobs
and old nodes can continue to read blobs written without layers, but enabling a
layer such as encryption changes the stored byte representation.

Every web node, proxy route, direct-upload path, variant generator, analyzer,
and Oban worker that may touch newly layered blobs must use BlobIO-aware
read/write paths before those layers are enabled.

## Delivered changes

### Logical IO boundary

`AshStorage.BlobIO` now centralizes logical reads, writes, direct-upload
preparation, and URL generation. Storage services still own the adapter work:
upload, download, delete, direct-upload instructions, and service URLs. BlobIO
owns the application-facing context around those calls so shared behavior does
not need to be duplicated in changes, calculations, variants, analyzers,
plugs, and background workers.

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

See [BlobIO Layers](blob-io-layers.md).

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

Application-owned Oban jobs should use BlobIO as the public storage boundary
when they process AshStorage blobs. The job payload should carry durable
identity, such as a blob id, resource module or known worker type, attachment
name, tenant, and application-specific output/finalization data. The worker can
then load the blob, recover the attachment definition, build a
`AshStorage.BlobIO.BlobContext`, and call `AshStorage.BlobIO.read/3`.

If the job creates stored output, write the new logical bytes through
`AshStorage.BlobIO.write/3` with a target `BlobContext`, then finalize the
domain relationship through the application's own Ash action or workflow.
Avoid passing storage keys, raw service options, plaintext DEKs, or large byte
payloads as the primary Oban interface.

### Envelope encryption

`AshStorage.BlobIO.Layer.Encryption` adds AES-256-GCM envelope encryption as a
normal BlobIO layer. The layer owns byte encryption and persisted envelope
metadata, while key managers own DEK wrapping, unwrapping, and optional
rewrapping. This gives applications one reusable encryption mechanism while
letting them choose Cloak, KMS, tenant-specific keys, recipient wrapping, or
other application-specific key-management policies.

See [BlobIO Encryption](blob-io-encryption.md).

## What this enables

BlobIO is useful when a storage concern needs the same answer across several
entry points: attachment changes, URL calculations, proxy routes, direct-upload
preparation, variants, analyzers, and Oban jobs. Putting those concerns in the
storage utility avoids purpose-specific application helpers that protect one
path while leaving another path to read raw bytes, expose a direct URL, or lose
per-blob metadata.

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
- **Background materialization and staging:** a future sibling to layers where
  Oban jobs receive a durable work item, staging locations, and explicit source
  and target material; triggered by variants, previews, document conversion, or
  staged direct uploads. See [BlobIO Materialization](blob-io-materialization.md).
- **Restricted-worker key handoff:** a future materialization mode where a
  privileged planner/finalizer supplies short-lived source and target material
  to workers that should not hold vault or KMS authority.
- **Client or browser encrypted serving:** a future serving mode where BlobIO
  can interpret the same persisted envelope metadata but return a richer
  direct-encrypted response instead of proxying plaintext bytes.

These are not all layers. Layers describe ordered logical IO behavior for a
blob. Variants, analyzers, staging, materialization, and application workflows
can use BlobIO without becoming layers themselves.
