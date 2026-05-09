defmodule AshStorage.BlobIOTest do
  use ExUnit.Case, async: false

  alias AshStorage.BlobIO
  alias AshStorage.Info
  alias AshStorage.Service
  alias AshStorage.Test.Post

  setup do
    Service.Test.reset!()
    :ok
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
end
