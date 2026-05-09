defmodule AshStorage.Test.LayeredPost do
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
    layers([{AshStorage.Test.StaticSuffixLayer, suffix: "-resource"}])
    blob_resource(AshStorage.Test.Blob)
    attachment_resource(AshStorage.Test.PolymorphicAttachment)

    has_one_attached(:cover_image,
      layers: [{AshStorage.Test.StaticSuffixLayer, suffix: "-cover"}]
    )

    has_many_attached(:documents,
      dependent: :detach,
      layers: [{AshStorage.Test.StaticSuffixLayer, suffix: "-document"}]
    )
  end

  attributes do
    uuid_primary_key :id
    attribute :title, :string, allow_nil?: false
  end

  actions do
    defaults [:read, :destroy, create: [:title], update: [:title]]
  end
end
