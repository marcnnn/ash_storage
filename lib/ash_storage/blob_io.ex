defmodule AshStorage.BlobIO do
  @moduledoc """
  Logical blob IO boundary.

  This module currently centralizes the existing raw service read/write flow
  without changing behavior. It is intentionally small: wrappers, staging,
  materializers, and serving policy can build on this boundary later.
  """

  alias AshStorage.BlobIO.BlobContext
  alias AshStorage.Info
  alias AshStorage.Service.Context
  alias AshStorage.Token

  @proxy_url_opts [:expires_in, :disposition, :filename]

  @doc "Read a blob's logical bytes from its configured storage service."
  def read(blob, %BlobContext{} = bctx) do
    blob = Ash.load!(blob, :parsed_service_opts)

    service_ctx =
      bctx
      |> BlobContext.put_blob(blob)
      |> BlobContext.to_service_context(blob.parsed_service_opts || [])
      |> Context.put_expected_md5(presence(blob.checksum))

    blob.service_name.download(blob.key, service_ctx)
  end

  @doc "Read raw service bytes for a key through the logical BlobIO boundary."
  def read_key(key, {service_mod, service_opts}, %BlobContext{} = bctx)
      when is_binary(key) and is_list(service_opts) do
    service_ctx = BlobContext.to_service_context(bctx, service_opts)
    service_mod.download(key, service_ctx)
  end

  @doc """
  Return the current serving strategy for a blob.

  Strategies currently include:

  - `{:service_url, url}` - use the configured storage service's URL.
  - `{:proxy_url, url}` - use an application proxy URL for the blob key.

  Returning a strategy instead of a bare URL gives wrappers, proxy-only serving,
  and pending staged objects one place to affect serving later.
  """
  def serving_strategy(blob, bctx, opts \\ [])

  def serving_strategy(nil, %BlobContext{}, _opts), do: :not_servable

  def serving_strategy(blob, %BlobContext{} = bctx, opts) when is_list(opts) do
    case serving_mode(opts) do
      :service_url -> service_url_strategy(blob, bctx, opts)
      :proxy -> proxy_url_strategy(blob, opts)
      _other -> :not_servable
    end
  end

  @doc "Return a URL for servable blobs, or `nil` otherwise."
  def url(blob, bctx, opts \\ [])

  def url(blob, %BlobContext{} = bctx, opts) when is_list(opts) do
    case serving_strategy(blob, bctx, opts) do
      {:service_url, url} -> url
      {:proxy_url, url} -> url
      _other -> nil
    end
  end

  defp service_url_strategy(blob, bctx, opts) do
    case resolve_service(bctx, opts) do
      {:ok, {service_mod, service_opts}} ->
        service_ctx =
          bctx
          |> BlobContext.put_blob(blob)
          |> BlobContext.to_service_context(service_opts)

        {:service_url, service_mod.url(blob.key, service_ctx)}

      {:error, _reason} ->
        :not_servable
    end
  end

  defp proxy_url_strategy(blob, opts) do
    case Keyword.fetch(opts, :proxy_base_url) do
      {:ok, base_url} when is_binary(base_url) ->
        url =
          base_url
          |> proxy_url(blob.key)
          |> maybe_sign_proxy_url(blob.key, opts)

        {:proxy_url, url}

      :error ->
        :not_servable
    end
  end

  @doc "Create a pending blob record and return service-specific direct upload info."
  def prepare_direct_upload(%BlobContext{} = bctx, opts) when is_list(opts) do
    filename = Keyword.fetch!(opts, :filename)
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")
    byte_size = Keyword.get(opts, :byte_size, 0)
    checksum = Keyword.get(opts, :checksum, "")
    metadata = Keyword.get(opts, :metadata, %{})
    ash_opts = Keyword.get(opts, :ash_opts, [])

    with {:ok, {service_mod, service_opts}} <- resolve_service(bctx, opts) do
      key = Keyword.get_lazy(opts, :key, &AshStorage.generate_key/0)
      service_ctx = BlobContext.to_service_context(bctx, service_opts)
      blob_resource = Info.storage_blob_resource!(bctx.resource)

      with {:ok, blob} <-
             Ash.create(
               blob_resource,
               %{
                 key: key,
                 filename: filename,
                 content_type: content_type,
                 byte_size: byte_size,
                 checksum: checksum,
                 service_name: service_mod,
                 service_opts: persistable_service_opts(service_mod, service_opts),
                 metadata: metadata
               },
               Keyword.merge(ash_opts, action: :create)
             ),
           {:ok, upload_info} <- service_mod.direct_upload(key, service_ctx) do
        {:ok, Map.put(upload_info, :blob, blob)}
      end
    end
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
  """
  def write(input, %BlobContext{} = bctx, opts) when is_list(opts) do
    filename = Keyword.fetch!(opts, :filename)
    content_type = Keyword.get(opts, :content_type, "application/octet-stream")
    metadata = Keyword.get(opts, :metadata, %{})
    create_action = Keyword.get(opts, :action, :create)
    ash_opts = Keyword.get(opts, :ash_opts, [])
    extra_attrs = Keyword.get(opts, :blob_attrs, %{})

    with {:ok, {service_mod, service_opts}} <- resolve_service(bctx, opts) do
      data = input_to_binary(input)
      key = Keyword.get_lazy(opts, :key, &AshStorage.generate_key/0)
      checksum = :crypto.hash(:md5, data) |> Base.encode64()
      byte_size = byte_size(data)

      service_ctx =
        bctx |> BlobContext.to_service_context(service_opts) |> Context.put_expected_md5(checksum)

      with {:ok, service_attrs} <- normalize_upload(service_mod.upload(key, data, service_ctx)) do
        blob_resource = Info.storage_blob_resource!(bctx.resource)

        blob_attrs =
          %{
            key: key,
            filename: filename,
            content_type: content_type,
            byte_size: byte_size,
            checksum: checksum,
            service_name: service_mod,
            service_opts: persistable_service_opts(service_mod, service_opts),
            metadata: metadata
          }
          |> Map.merge(extra_attrs)
          |> Map.merge(service_attrs)

        Ash.create(blob_resource, blob_attrs, Keyword.merge(ash_opts, action: create_action))
      end
    end
  end

  defp resolve_service(bctx, opts) do
    case Keyword.fetch(opts, :service) do
      {:ok, {service_mod, service_opts}} -> {:ok, {service_mod, service_opts}}
      :error -> resolve_service_from_context(bctx)
    end
  end

  defp resolve_service_from_context(%BlobContext{resource: resource, attachment: attachment})
       when not is_nil(resource) and not is_nil(attachment) do
    case Info.service_for_attachment(resource, attachment) do
      {:ok, service} -> {:ok, service}
      :error -> {:error, :no_service_configured}
    end
  end

  defp resolve_service_from_context(_bctx), do: {:error, :no_service_configured}

  defp serving_mode(opts),
    do: Keyword.get(opts, :serve, Keyword.get(opts, :strategy, :service_url))

  defp proxy_url(base_url, key) do
    base_url = String.trim_trailing(base_url, "/")
    key = String.trim_leading(key, "/")

    "#{base_url}/#{key}"
  end

  defp maybe_sign_proxy_url(url, key, opts) do
    case Keyword.get(opts, :proxy_secret, Keyword.get(opts, :secret)) do
      nil -> url
      secret -> Token.signed_url(url, secret, key, Keyword.take(opts, @proxy_url_opts))
    end
  end

  defp normalize_upload(:ok), do: {:ok, %{}}
  defp normalize_upload({:ok, attrs}) when is_map(attrs), do: {:ok, attrs}
  defp normalize_upload({:error, _} = error), do: error

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value

  defp persistable_service_opts(service_mod, service_opts) do
    if function_exported?(service_mod, :service_opts_fields, 0) do
      fields = service_mod.service_opts_fields()
      field_names = Keyword.keys(fields)

      service_opts
      |> Keyword.take(field_names)
      |> Map.new()
    else
      %{}
    end
  end

  defp input_to_binary(%Ash.Type.File{} = file) do
    {:ok, device} = Ash.Type.File.open(file, [:read, :binary])
    data = IO.binread(device, :eof)
    File.close(device)
    data
  end

  defp input_to_binary(%File.Stream{} = stream),
    do: Enum.into(stream, <<>>, &IO.iodata_to_binary/1)

  defp input_to_binary(data) when is_binary(data), do: data
  defp input_to_binary(data) when is_list(data), do: IO.iodata_to_binary(data)
end
