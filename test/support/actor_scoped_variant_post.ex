defmodule AshStorage.Test.ActorScopedKeyManager do
  @moduledoc false
  # A key manager that binds the DEK to the actor on the operation: only the
  # principal that wrote a blob can unwrap it, and an operation with no actor
  # cannot unwrap at all.
  #
  # This is the shape real actor-scoped managers have (ash_envelope's
  # `KeyManagers.Asymmetric` and `KeyManagers.KeyGrants` both resolve key
  # material off `blob_context.actor`), and it is what makes
  # `AshStorage.Test.ActorScopedVariantPost` a regression test for the variant
  # pipeline dropping the actor: with no actor on the read, the source blob of
  # a variant simply cannot be decrypted.
  #
  # Not a real key manager — the "wrapping" is base64.

  @behaviour AshStorage.Encryption.KeyManager

  alias AshStorage.BlobIO.Reader
  alias AshStorage.BlobIO.Writer

  @format "actor-scoped-test"

  @impl true
  def wrap_dek(dek, %Writer.Operation{blob_context: bctx}, _opts) when is_binary(dek) do
    with {:ok, actor} <- require_actor(bctx) do
      {:ok, %{"format" => @format, "actor" => actor, "ciphertext" => Base.encode64(dek)}}
    end
  end

  @impl true
  def unwrap_dek(
        %{"format" => @format, "actor" => owner, "ciphertext" => ciphertext},
        %Reader.Operation{blob_context: bctx},
        _opts
      )
      when is_binary(ciphertext) do
    with {:ok, reader} <- require_actor(bctx) do
      if reader == owner do
        decode(ciphertext)
      else
        {:error, {:wrong_principal, reader}}
      end
    end
  end

  def unwrap_dek(_wrapped_dek, %Reader.Operation{}, _opts) do
    {:error, {:invalid_actor_scoped_key_metadata, "wrapped_dek"}}
  end

  # Stringified so the comparison survives the blob-metadata round-trip, which
  # is JSON for real data layers.
  defp require_actor(%{actor: nil}), do: {:error, :missing_principal}
  defp require_actor(%{actor: actor}), do: {:ok, to_string(actor)}

  defp decode(ciphertext) do
    case Base.decode64(ciphertext) do
      {:ok, dek} -> {:ok, dek}
      :error -> {:error, {:invalid_actor_scoped_key_metadata, "ciphertext"}}
    end
  end
end

defmodule AshStorage.Test.ActorScopedVariantPost do
  @moduledoc false
  # An attachment whose encryption layer can only be unwrapped by the actor that
  # wrote it, carrying both an eager and an on-demand variant so both variant
  # entry points (`Changes.Attach` and the URL calculation) are exercised.
  use Ash.Resource,
    domain: AshStorage.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshStorage]

  ets do
    private? true
  end

  storage do
    service({AshStorage.Service.Test, []})
    blob_resource(AshStorage.Test.Blob)
    attachment_resource(AshStorage.Test.Attachment)

    has_one_attached :document do
      layer({AshStorage.Layer.Encryption, key_manager: AshStorage.Test.ActorScopedKeyManager},
        metadata_key: "actor-scoped-envelope"
      )

      variant(:eager_uppercase, AshStorage.Test.UppercaseVariant, generate: :eager)
      variant(:uppercase, AshStorage.Test.UppercaseVariant)
    end
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false
  end

  actions do
    defaults [:read, :destroy, create: [:title], update: []]
  end
end
