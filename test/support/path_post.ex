defmodule AshStorage.Test.PathBuilder do
  @moduledoc false

  def avatar(bctx, changeset, prefix) do
    title = Ash.Changeset.get_attribute(changeset, :title) || bctx.record.title
    "#{prefix}/#{bctx.actor.org_id}/#{title}/#{AshStorage.generate_key()}"
  end

  def direct_upload(bctx, prefix) do
    "#{prefix}/#{bctx.actor.org_id}/#{AshStorage.generate_key()}"
  end
end

defmodule AshStorage.Test.PathPost do
  @moduledoc false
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
    attachment_resource(AshStorage.Test.PolymorphicAttachment)

    has_one_attached :avatar do
      path(fn bctx, changeset ->
        title = Ash.Changeset.get_attribute(changeset, :title) || bctx.record.title
        "avatars/#{bctx.actor.org_id}/#{title}/#{AshStorage.generate_key()}"
      end)
    end

    has_many_attached :documents do
      path(fn bctx ->
        "documents/#{bctx.actor.org_id}/#{AshStorage.generate_key()}"
      end)
    end

    has_one_attached(:mfa_avatar, path: {AshStorage.Test.PathBuilder, :avatar, ["mfa_avatars"]})

    has_many_attached(:mfa_documents,
      path: {AshStorage.Test.PathBuilder, :direct_upload, ["mfa_documents"]}
    )

    has_one_attached(:static_asset, path: "static/assets/fixed.txt")
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false
  end

  actions do
    defaults [:read, create: [:title]]
  end
end
