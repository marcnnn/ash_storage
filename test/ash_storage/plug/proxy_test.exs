defmodule AshStorage.Plug.ProxyTest do
  use ExUnit.Case, async: false

  import Plug.Test

  alias AshStorage.Plug.Proxy
  alias AshStorage.Service
  alias AshStorage.Test.LayeredPost

  defmodule PrefixReadLayer do
    @behaviour AshStorage.BlobIO.Layer

    @impl true
    def layer_id(_opts), do: "proxy-prefix"

    @impl true
    def read(read, _opts) do
      {:ok, %{read | data: String.replace_prefix(read.data, "wrapped:", "")}}
    end
  end

  setup do
    Service.Test.reset!()
    :ok
  end

  defp call(path, opts \\ []) do
    plug_opts =
      Proxy.init(
        Keyword.merge(
          [service: {Service.Test, []}],
          opts
        )
      )

    conn(:get, path)
    |> Proxy.call(plug_opts)
  end

  describe "proxying files" do
    test "serves file from storage service" do
      ctx = Service.Context.new([])
      Service.Test.upload("test/file.txt", "proxy content", ctx)

      conn = call("/test/file.txt")
      assert conn.status == 200
      assert conn.resp_body == "proxy content"
    end

    test "serves file through BlobIO with configured service opts" do
      table = __MODULE__.ConfiguredProxy
      Service.Test.start(name: table)
      Service.Test.reset!(name: table)

      ctx = Service.Context.new(name: table)
      Service.Test.upload("test/file.txt", "configured proxy content", ctx)

      conn = call("/test/file.txt", service: {Service.Test, [name: table]})
      assert conn.status == 200
      assert conn.resp_body == "configured proxy content"
    end

    test "passes explicit layers to the key-only BlobIO proxy handoff" do
      ctx = Service.Context.new([])
      Service.Test.upload("test/file.txt", "wrapped:proxy content", ctx)

      conn = call("/test/file.txt", layers: [PrefixReadLayer])
      assert conn.status == 200
      assert conn.resp_body == "proxy content"
    end

    test "serves blob-aware proxy requests through persisted layer metadata" do
      {:ok, attachment} = AshStorage.Info.attachment(LayeredPost, :cover_image)

      bctx =
        AshStorage.BlobIO.BlobContext.new(
          resource: LayeredPost,
          attachment: attachment,
          operation: :attach
        )

      {:ok, blob} =
        AshStorage.BlobIO.write("layered proxy content", bctx,
          filename: "layered.txt",
          content_type: "text/plain"
        )

      assert {:ok, "layered proxy content-resource-cover"} =
               Service.Test.download(blob.key, [])

      plug_opts = Proxy.init(resource: LayeredPost, attachment: :cover_image)
      conn = conn(:get, "/#{blob.key}") |> Proxy.call(plug_opts)

      assert conn.status == 200
      assert conn.resp_body == "layered proxy content"

      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert content_type =~ "text/plain"
    end

    test "sets content-type from key extension" do
      ctx = Service.Context.new([])
      Service.Test.upload("photo.jpg", "image data", ctx)

      conn = call("/photo.jpg")
      assert conn.status == 200
      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert content_type =~ "image/jpeg"
    end

    test "uses blob filename extension when stored content-type is generic" do
      {:ok, attachment} = AshStorage.Info.attachment(LayeredPost, :cover_image)

      bctx =
        AshStorage.BlobIO.BlobContext.new(
          resource: LayeredPost,
          attachment: attachment,
          operation: :attach
        )

      {:ok, blob} =
        AshStorage.BlobIO.write("pdf content", bctx,
          filename: "report.pdf",
          content_type: "application/octet-stream"
        )

      plug_opts = Proxy.init(resource: LayeredPost, attachment: :cover_image)
      conn = conn(:get, "/#{blob.key}") |> Proxy.call(plug_opts)

      assert conn.status == 200

      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert content_type =~ "application/pdf"
    end

    test "sets inline content-disposition with sanitized filename" do
      ctx = Service.Context.new([])
      Service.Test.upload("documents/file.enc", "pdf content", ctx)

      conn = call(~s(/documents/file.enc?disposition=inline&filename=report"bad.pdf))
      assert conn.status == 200

      [content_disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      assert content_disposition == ~s(inline; filename="report_bad.pdf")
    end

    test "uses blob filename as content-type hint for encrypted keys" do
      {:ok, attachment} = AshStorage.Info.attachment(LayeredPost, :cover_image)

      filename = "2024-04 Labs Lipid.pdf"

      bctx =
        AshStorage.BlobIO.BlobContext.new(
          resource: LayeredPost,
          attachment: attachment,
          operation: :attach
        )

      {:ok, blob} =
        AshStorage.BlobIO.write("pdf content", bctx,
          key: "documents/file.enc",
          filename: filename,
          content_type: "application/octet-stream"
        )

      plug_opts = Proxy.init(resource: LayeredPost, attachment: :cover_image)

      conn =
        conn(:get, "/#{blob.key}?disposition=inline&filename=#{URI.encode_www_form(filename)}")
        |> Proxy.call(plug_opts)

      assert conn.status == 200

      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      assert content_type =~ "application/pdf"

      [content_disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      assert content_disposition == ~s(inline; filename="#{filename}")
    end

    test "does not use signed filename as content-type hint for key-only proxying" do
      ctx = Service.Context.new([])
      Service.Test.upload("documents/file.enc", "pdf content", ctx)

      filename = "2024-04 Labs Lipid.pdf"
      conn = call("/documents/file.enc?filename=#{URI.encode_www_form(filename)}")

      assert conn.status == 200

      [content_type] = Plug.Conn.get_resp_header(conn, "content-type")
      refute content_type =~ "application/pdf"
    end

    test "returns 404 for missing files" do
      conn = call("/nonexistent.txt")
      assert conn.status == 404
    end

    test "returns 404 for empty path" do
      conn = call("/")
      assert conn.status == 404
    end
  end

  describe "signed URLs" do
    @secret "proxy-secret-key-32bytes!!!!!!!!"

    test "rejects requests without token" do
      ctx = Service.Context.new([])
      Service.Test.upload("secret.txt", "secret data", ctx)

      conn = call("/secret.txt", secret: @secret)
      assert conn.status == 403
    end

    test "serves file with valid token" do
      ctx = Service.Context.new([])
      Service.Test.upload("secret.txt", "secret data", ctx)

      expires = System.system_time(:second) + 3600
      token = AshStorage.Token.sign(@secret, "secret.txt", expires)

      plug_opts =
        Proxy.init(
          service: {Service.Test, []},
          secret: @secret
        )

      conn =
        conn(:get, "/secret.txt?token=#{URI.encode_www_form(token)}&expires=#{expires}")
        |> Plug.Conn.fetch_query_params()
        |> Proxy.call(plug_opts)

      assert conn.status == 200
      assert conn.resp_body == "secret data"
    end
  end
end
