defmodule AshStorage.Plug.Proxy do
  @moduledoc """
  A Plug that proxies file downloads through your application from any storage service.

  Useful when you want to:
  - Keep S3 bucket URLs private
  - Add authentication checks before serving files
  - Provide a consistent URL scheme regardless of storage backend

  ## Usage

  In your router:

      forward "/storage", AshStorage.Plug.Proxy,
        service: {AshStorage.Service.S3, bucket: "my-bucket", region: "us-east-1"}

  For layer-aware proxy serving, point the proxy at a resource attachment. The
  proxy will resolve the blob record by key and read through `BlobIO.read/3`,
  so layers that need persisted blob metadata can decrypt or unwrap correctly:

      forward "/private/storage", AshStorage.Plug.Proxy,
        resource: MyApp.Post,
        attachment: :document

  With signed URL verification:

      forward "/storage", AshStorage.Plug.Proxy,
        service: {AshStorage.Service.S3, bucket: "my-bucket"},
        secret: "a-long-secret-key"

  ## Options

  - `:service` - the `{module, opts}` tuple for key-only proxy serving
  - `:resource` - host resource for blob-aware proxy serving
  - `:attachment` - attachment name on `:resource` for blob-aware proxy serving
  - `:blob_resource` - blob resource for blob-aware proxy serving when
    `:resource`/`:attachment` context is not available
  - `:layers` - explicit BlobIO layers for key-only or `:blob_resource` proxy paths
  - `:secret` - secret key for verifying signed URLs
  - `:content_type_fallback` - default Content-Type (default: `"application/octet-stream"`)
  """

  @behaviour Plug

  require Ash.Query

  alias AshStorage.BlobIO
  alias AshStorage.Info
  alias AshStorage.Plug.ResponseMetadata

  @impl true
  def init(opts) do
    {resource, attachment_def, blob_resource} = resolve_blob_options(opts)
    {service_mod, service_opts} = resolve_service_options(opts, blob_resource)

    %{
      resource: resource,
      attachment: attachment_def,
      blob_resource: blob_resource,
      service_mod: service_mod,
      service_opts: service_opts,
      layers: Keyword.get(opts, :layers, []),
      secret: Keyword.get(opts, :secret),
      content_type_fallback: Keyword.get(opts, :content_type_fallback, "application/octet-stream")
    }
  end

  # sobelow_skip ["XSS.ContentType", "XSS.SendResp"]
  @impl true
  def call(conn, opts) do
    key = conn.path_info |> Enum.join("/")

    if key == "" do
      conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()
    else
      case verify_signature(conn, opts) do
        :ok ->
          serve_key(conn, key, opts)

        {:error, :forbidden} ->
          conn |> Plug.Conn.send_resp(403, "Forbidden") |> Plug.Conn.halt()
      end
    end
  end

  defp serve_key(conn, key, %{blob_resource: nil} = opts) do
    bctx = BlobIO.BlobContext.new(operation: :serve)

    BlobIO.read_key(key, {opts.service_mod, opts.service_opts}, bctx, layers: opts.layers)
    |> send_blob_response(conn, key, opts)
  end

  defp serve_key(conn, key, %{blob_resource: blob_resource} = opts) do
    with {:ok, blob} <- fetch_blob(blob_resource, key),
         bctx =
           BlobIO.BlobContext.new(
             resource: opts.resource,
             attachment: opts.attachment,
             blob: blob,
             operation: :serve
           ),
         {:ok, data} <- BlobIO.read(blob, bctx, layers: opts.layers) do
      send_blob_response({:ok, data}, conn, content_path(blob, key), opts, blob)
    else
      {:error, :not_found} ->
        conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()

      {:error, _reason} ->
        conn |> Plug.Conn.send_resp(502, "Bad Gateway") |> Plug.Conn.halt()
    end
  end

  defp send_blob_response(result, conn, path, opts, blob \\ nil)

  defp send_blob_response({:ok, data}, conn, path, opts, blob) do
    content_type =
      ResponseMetadata.content_type(path,
        blob: blob,
        fallback: opts.content_type_fallback
      )

    conn
    |> Plug.Conn.put_resp_content_type(content_type)
    |> ResponseMetadata.put_content_disposition(
      blob: blob,
      allowed_dispositions: ["attachment", "inline"]
    )
    |> Plug.Conn.send_resp(200, data)
    |> Plug.Conn.halt()
  end

  defp send_blob_response({:error, :not_found}, conn, _path, _opts, _blob) do
    conn |> Plug.Conn.send_resp(404, "Not Found") |> Plug.Conn.halt()
  end

  defp send_blob_response({:error, _reason}, conn, _path, _opts, _blob) do
    conn |> Plug.Conn.send_resp(502, "Bad Gateway") |> Plug.Conn.halt()
  end

  defp fetch_blob(blob_resource, key) do
    case blob_resource
         |> Ash.Query.filter(key == ^key)
         |> Ash.read_one() do
      {:ok, nil} -> {:error, :not_found}
      {:ok, blob} -> {:ok, blob}
      {:error, reason} -> {:error, reason}
    end
  end

  defp content_path(%{filename: filename}, _key) when is_binary(filename) and filename != "",
    do: filename

  defp content_path(_blob, key), do: key

  defp resolve_blob_options(opts) do
    resource = Keyword.get(opts, :resource)
    attachment_name = Keyword.get(opts, :attachment)
    blob_resource = Keyword.get(opts, :blob_resource)

    case {resource, attachment_name, blob_resource} do
      {nil, nil, blob_resource} ->
        {nil, nil, blob_resource}

      {resource, attachment_name, nil}
      when not is_nil(resource) and not is_nil(attachment_name) ->
        {:ok, attachment_def} = Info.attachment(resource, attachment_name)
        {resource, attachment_def, Info.storage_blob_resource!(resource)}

      {resource, attachment_name, blob_resource}
      when not is_nil(resource) and not is_nil(attachment_name) ->
        {:ok, attachment_def} = Info.attachment(resource, attachment_name)
        {resource, attachment_def, blob_resource}

      {_resource, _attachment_name, _blob_resource} ->
        raise ArgumentError,
              "expected both :resource and :attachment for blob-aware proxy serving"
    end
  end

  defp resolve_service_options(opts, nil) do
    Keyword.fetch!(opts, :service)
  end

  defp resolve_service_options(opts, _blob_resource) do
    Keyword.get(opts, :service, {nil, []})
  end

  defp verify_signature(_conn, %{secret: nil}), do: :ok

  defp verify_signature(conn, %{secret: secret}) do
    params = Plug.Conn.fetch_query_params(conn).query_params

    with token when is_binary(token) <- params["token"],
         expires when is_binary(expires) <- params["expires"],
         {expires_at, ""} <- Integer.parse(expires),
         true <- expires_at > System.system_time(:second) do
      key = conn.path_info |> Enum.join("/")
      expected = AshStorage.Token.sign(secret, key, expires_at)

      if Plug.Crypto.secure_compare(token, expected) do
        :ok
      else
        {:error, :forbidden}
      end
    else
      _ -> {:error, :forbidden}
    end
  end
end
