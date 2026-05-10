# BlobIO Materialization

This is a future-direction note, not part of the delivered BlobIO encryption
API. The delivered BlobIO stack gives AshStorage a context-aware logical read,
write, direct-upload, serving, and layer boundary. Materialization is the next
possible boundary: a durable plan for background work that reads one or more
logical blobs, produces one or more outputs, and finalizes those outputs as
canonical blob records.

Variants, analyzers, document previews, staged direct uploads, and restricted
worker key handoff all point at this same shape. They are not all layers.
Layers describe ordered IO behavior for a blob; materialization describes how
background work moves bytes through staging, workers, and finalization.

## Why materialization exists

The current BlobIO layer proposal can stay synchronous and in-memory. A normal
attach writes a source blob, variants can read it through `BlobIO.read/3`, and
derived blobs can be written through `BlobIO.write/3`.

Larger or stricter workflows need more durable state:

- work may happen after the request transaction;
- source and target bytes may live in temporary durable objects;
- variants may produce several known outputs or dynamic outputs discovered
  during transformation;
- output blob records should become durable domain facts only after bytes and
  metadata are valid;
- failed jobs need retry, cleanup, and orphan handling;
- some workers should process one job without holding broad key-manager
  authority.

That state is awkward to hide in a layer callback. It fits a planner, worker,
and finalizer model better.

## Planner, worker, finalizer

### Planner

The planner runs with application authority. It resolves the source blob,
resource, attachment, actor, tenant, configured layers, expected outputs, and
any staging policy. It persists a compact work item and enqueues Oban with a
work item id instead of a large informal argument payload.

For known-output variants, the planner may also allocate target staging keys,
pre-generate target encryption material, or record expected checksums, content
types, filenames, and variant digests.

### Worker

The worker loads the work item, reads source bytes through a material-aware
BlobIO path, runs the transformer/analyzer/derivation, and writes outputs to
staging or a finalizable target location. It should return a result manifest
rather than directly creating canonical blob records unless the work item
explicitly allows trusted worker finalization.

## Application-owned Oban jobs today

Applications do not need a future materialization subsystem just to make their
own Oban workers layer-aware. Treat BlobIO as the public boundary for stored
blob bytes: enqueue durable identity, resolve context in the worker, and use
`AshStorage.BlobIO.read/3` and `AshStorage.BlobIO.write/3` instead of calling
storage services directly.

For example, a job that processes an existing blob can carry a blob id, tenant,
attachment name, and whatever application ids are needed for finalization. The
worker can reconstruct the logical read context:

```elixir
{:ok, attachment_def} = AshStorage.Info.attachment(MyApp.Document, :source)
{:ok, blob} = Ash.get(MyApp.Blob, blob_id, tenant: tenant)

bctx =
  AshStorage.BlobIO.BlobContext.new(
    resource: MyApp.Document,
    attachment: attachment_def,
    blob: blob,
    tenant: tenant,
    operation: :application_job
  )

{:ok, source_bytes} = AshStorage.BlobIO.read(blob, bctx)
```

If the job creates a new stored artifact, build a target context and write the
logical bytes through BlobIO:

```elixir
{:ok, target_attachment_def} =
  AshStorage.Info.attachment(MyApp.Document, :preview)

target_bctx =
  AshStorage.BlobIO.BlobContext.new(
    resource: MyApp.Document,
    attachment: target_attachment_def,
    tenant: tenant,
    operation: :application_job
  )

{:ok, preview_blob} =
  AshStorage.BlobIO.write(preview_bytes, target_bctx,
    filename: "preview.pdf",
    content_type: "application/pdf",
    metadata: %{}
  )
```

The application should then link `preview_blob` to its domain object through
its own Ash action or workflow. BlobIO writes bytes and creates blob records;
application code still owns job semantics, authorization posture, and domain
finalization.

Use `AshStorage.BlobIO.read_key/4` only for explicit raw handoff cases where
the caller already knows the service and layer chain. For ordinary application
jobs that start from persisted blob records, prefer `read/3` so persisted
layer metadata, encryption envelopes, checksums, and future materialization
state have one consistent path.

### Finalizer

The finalizer validates worker output, writes or promotes canonical blobs,
attaches persisted layer metadata, links variants or other relationships,
clears pending state, and deletes staging objects. Keeping this step privileged
lets applications validate outputs and apply canonical key-management rules in
one place.

## Staging

Staging is one implementation strategy for materialization. It gives workers a
durable place to put intermediate bytes without making those bytes canonical
blob records.

A minimal staging feature would provide:

- temporary service or service-option selection;
- staging key allocation;
- TTL or expiration metadata;
- cleanup on success, failure, and expiration;
- promotion, copy, or final write semantics;
- observability for stuck work.

For encrypted final blobs, a practical first version can use service-managed
encryption for staged objects and let a privileged finalizer write canonical
encrypted blobs through normal BlobIO. That supports direct-upload-like
ergonomics without exposing canonical blob DEKs to the browser or worker.

## Restricted workers

Restricted-worker key handoff is an advanced materialization mode. The normal
deployment shape is simpler: Oban workers run with the same runtime key-manager
configuration as the web process, read encrypted blobs through BlobIO, and
write derived blobs through the attachment's configured layers.

Some applications may want a smaller worker trust boundary:

- workers run in a separate environment with fewer secrets;
- workers are allowed to process a specific blob but not unwrap any blob owned
  by the application;
- job tables may contain encrypted job material but must not contain plaintext
  DEKs;
- external workers, language-specific processors, or batch pools should not
  hold the primary vault/KMS credentials.

In that model, the planner can unwrap or KMS-rewrap source DEKs and wrap
job-scoped material with a worker vault. The worker unwraps only the material
for that job. The finalizer writes canonical metadata through the primary
application key manager.

## Relationship to canonical rewrap

`AshStorage.BlobIO.Encryption.rewrap/3` changes canonical blob metadata. It is
for key rotation, sharing-policy changes, or promotion to new canonical
handling rules. It is not a job-material handoff API, because job material is
temporary operational state rather than durable blob metadata.

Materialization may use rewrap-like key operations internally, but it should
keep three kinds of state separate:

- **Canonical blob metadata:** long-lived layer ids, formats, IV/tag data, and
  wrapped DEKs needed to read the blob later.
- **Materialization state:** short-lived work item data, staging keys, result
  manifests, and encrypted job material.
- **Runtime configuration:** key-manager modules, vaults, credentials, KMS
  clients, and policy code.

## Required primitives

The delivered BlobIO stack does not yet include these primitives:

- **Work item descriptors:** source blobs, resource/attachment context,
  expected outputs, status, expiry, and staging references.
- **Material-aware reads:** a way to read with supplied source material instead
  of unwrapping canonical blob metadata through the attachment key manager.
- **Material-aware writes or finalization:** a way to write staged outputs with
  prearranged target material, or to let a privileged finalizer write final
  blobs through normal BlobIO.
- **Oban handoff shape:** jobs should carry a work item id or material
  reference, not plaintext DEKs or large ad hoc payloads.
- **Expiry and cleanup:** abandoned work items and staging objects need TTLs,
  sweepers, retry behavior, and terminal failure semantics.
- **Security tests for restricted mode:** workers should not call the primary
  key manager, persisted material should stay wrapped, missing material should
  fail clearly, and finalization should create canonical metadata through the
  primary rules.

## Position

Keep the core encryption proposal focused on canonical envelope encryption,
BlobIO-aware derivations, proxy serving, and canonical DEK rewrap. Document
materialization as the future umbrella for staging, direct-upload finalization,
larger background derivations, and restricted-worker key handoff. That explains
why BlobIO has a context-rich boundary without making every application adopt a
durable materialization subsystem immediately.
