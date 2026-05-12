defmodule AshStorage.BlobIO do
  @moduledoc """
  Logical blob IO boundary.

  This module centralizes the existing raw service read/write flow without
  changing unlayered blob behavior. It is intentionally small: layers, serving
  policy, variants, analyzers, and application jobs can build on this boundary
  without each caller inventing its own service handoff shape.

  BlobIO layers may be configured on the `storage` DSL, on an attachment, or
  supplied explicitly per call for raw handoff paths such as `read_key/4`.
  Layer modules receive phase-specific operation payloads for the parts of the
  BlobIO chain they implement.

  See the `BlobIO`, `Layers`, and `Encryption` guides for the
  architecture, layer metadata model, and encryption/key-management examples.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.BlobIO.DirectUploads
  alias AshStorage.BlobIO.Reader
  alias AshStorage.BlobIO.Serving
  alias AshStorage.BlobIO.Writer

  @doc "Read a blob's logical bytes from its configured storage service."
  def read(blob, %BlobContext{} = bctx, opts \\ []) when is_list(opts) do
    Reader.read(blob, bctx, opts)
  end

  @doc "Read raw service bytes for a key through the logical BlobIO boundary."
  def read_key(key, service, %BlobContext{} = bctx, opts \\ []) when is_list(opts) do
    Reader.read_key(key, service, bctx, opts)
  end

  @doc "Return the current serving strategy for a blob."
  def serving_strategy(blob, %BlobContext{} = bctx, opts \\ []) when is_list(opts) do
    Serving.strategy(blob, bctx, opts)
  end

  @doc "Return a URL for servable blobs, or `nil` otherwise."
  def url(blob, %BlobContext{} = bctx, opts \\ []) when is_list(opts) do
    Serving.url(blob, bctx, opts)
  end

  @doc "Create a pending blob record and return service-specific direct upload info."
  def prepare_direct_upload(%BlobContext{} = bctx, opts) when is_list(opts) do
    DirectUploads.prepare(bctx, opts)
  end

  @doc """
  Write logical bytes to storage and create a blob record.

  Options:

  - `:filename` - required filename stored on the blob.
  - `:content_type` - MIME type, defaults to `"application/octet-stream"`.
  - `:metadata` - blob metadata, defaults to `%{}`.
  - `:service` - optional `{service_mod, service_opts}` tuple. Defaults to
    resolving the service from `bctx.resource` and `bctx.attachment`.
  - `:ash_opts` - options passed to `Ash.create/3`.
  - `:action` - create action, defaults to `:create`.
  - `:blob_attrs` - additional blob attributes, e.g. variant linkage.
  - `:layers` - optional BlobIO layer modules or `{module, opts}` tuples.
  """
  def write(input, %BlobContext{} = bctx, opts) when is_list(opts) do
    Writer.write(input, bctx, opts)
  end
end
