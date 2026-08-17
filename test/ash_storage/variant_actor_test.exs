defmodule AshStorage.VariantActorTest do
  @moduledoc """
  Locks the actor threading through `AshStorage.VariantGenerator`.

  `AshStorage.Test.ActorScopedKeyManager` refuses to unwrap a DEK unless the
  reading operation carries the same actor that wrote it, so a variant of an
  encrypted blob can only be produced if the actor reaches `BlobIO.read/2` —
  and the re-encrypted variant is only readable back if it also reached
  `BlobIO.write/3`.

  Before the actor was threaded through, `VariantGenerator` built its
  `BlobContext` with `actor: nil` on both sides and no call site passed one, so
  every one of these paths failed with `:missing_principal`.
  """
  use ExUnit.Case, async: false

  alias AshStorage.Test.ActorScopedVariantPost

  @owner :alice

  setup do
    AshStorage.Service.Test.reset!()
    :ok
  end

  defp attach(content \\ "hello world", opts) do
    post =
      ActorScopedVariantPost
      |> Ash.Changeset.for_create(:create, %{title: "scoped"})
      |> Ash.create!()

    AshStorage.Operations.attach(
      post,
      :document,
      content,
      Keyword.merge([filename: "secret.txt", content_type: "text/plain"], opts)
    )
  end

  defp read_variant(variant) do
    {:ok, attachment} = AshStorage.Info.attachment(ActorScopedVariantPost, :document)

    bctx =
      AshStorage.BlobIO.BlobContext.new(
        resource: ActorScopedVariantPost,
        attachment: attachment,
        blob: variant,
        actor: @owner,
        operation: :download
      )

    AshStorage.BlobIO.read(variant, bctx)
  end

  describe "eager variants (Changes.Attach)" do
    test "the attaching actor is carried into the variant read and write" do
      {:ok, %{record: post}} = attach(actor: @owner)

      post = Ash.load!(post, [document: [blob: :variants]], actor: @owner)
      variant = Enum.find(post.document.blob.variants, &(&1.variant_name == "eager_uppercase"))

      assert variant != nil,
             "eager variant was not generated — the actor did not reach BlobIO.read/2"

      # Written through the layer chain, so it is not the transform's plaintext
      # at rest, and it is owned by the same actor.
      {:ok, at_rest} = AshStorage.Service.Test.download(variant.key, [])
      refute at_rest == "HELLO WORLD"

      layers = get_in(variant.metadata, ["ash_storage", "blob_io", "layers"])
      envelope = Enum.find(layers, &(&1["layer_metadata_key"] == "actor-scoped-envelope"))
      assert envelope["metadata"]["wrapped_dek"]["actor"] == to_string(@owner)

      assert {:ok, "HELLO WORLD"} = read_variant(variant)
    end

    test "a different actor cannot read the variant back" do
      {:ok, %{record: post}} = attach(actor: @owner)
      post = Ash.load!(post, [document: [blob: :variants]], actor: @owner)
      variant = Enum.find(post.document.blob.variants, &(&1.variant_name == "eager_uppercase"))

      {:ok, attachment} = AshStorage.Info.attachment(ActorScopedVariantPost, :document)

      bctx =
        AshStorage.BlobIO.BlobContext.new(
          resource: ActorScopedVariantPost,
          attachment: attachment,
          blob: variant,
          actor: :mallory,
          operation: :download
        )

      assert {:error, _} = AshStorage.BlobIO.read(variant, bctx)
    end
  end

  # The URL calculation's return value is not the subject here: this layer
  # serves only via `:proxy_base_url`, which this resource does not set, so
  # `BlobIO.url/3` yields nil for every encrypted blob regardless of the actor.
  # What the load is being used for is its side effect — generating the variant.
  describe "on-demand variants (URL calculation)" do
    test "the loading actor is carried into generation" do
      {:ok, %{record: post}} = attach(actor: @owner)

      post = Ash.load!(post, [document: [blob: :variants]], actor: @owner)
      assert Enum.find(post.document.blob.variants, &(&1.variant_name == "uppercase")) == nil

      post = Ash.load!(post, :document_uppercase_url, actor: @owner)

      post = Ash.load!(post, [document: [blob: :variants]], actor: @owner)
      variant = Enum.find(post.document.blob.variants, &(&1.variant_name == "uppercase"))

      assert variant != nil,
             "on-demand variant was not generated — the actor did not reach BlobIO.read/2"

      assert {:ok, "HELLO WORLD"} = read_variant(variant)
    end

    test "no variant is generated for a load with no actor" do
      {:ok, %{record: post}} = attach(actor: @owner)

      post = Ash.load!(post, :document_uppercase_url)

      post = Ash.load!(post, [document: [blob: :variants]], actor: @owner)
      assert Enum.find(post.document.blob.variants, &(&1.variant_name == "uppercase")) == nil
    end
  end
end
