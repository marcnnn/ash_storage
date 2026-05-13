defmodule AshStorage.BlobIO.Operation do
  @moduledoc """
  Shared state structs embedded in BlobIO phase operations.

  Phase modules own the operation flow. These structs group the parts of that
  flow that have a coherent purpose across phases without turning operations
  into a generic attribute bag.
  """

  defmodule ServiceState do
    @moduledoc """
    Storage service state carried by BlobIO phase operations.

    `opts` are the mutable service options visible to layers. `context` is
    rebuilt from those options when crossing the storage adapter boundary.
    """

    alias AshStorage.Service

    defstruct [:mod, :context, opts: []]

    @type t :: %__MODULE__{
            mod: module() | nil,
            context: Service.Context.t() | nil,
            opts: keyword()
          }

    @doc "Build service state from a resolved storage service pair."
    def new(mod, opts) when is_list(opts), do: %__MODULE__{mod: mod, opts: opts}
  end

  defmodule BlobDraft do
    @moduledoc """
    Draft blob-row attributes carried by write and direct-upload operations.

    Layers may adjust these fields before BlobIO persists the blob record.
    """

    defstruct [
      :key,
      :filename,
      :content_type,
      :checksum,
      :byte_size,
      attrs: %{},
      metadata: %{}
    ]

    @type t :: %__MODULE__{
            key: String.t(),
            filename: String.t(),
            content_type: String.t(),
            checksum: String.t() | nil,
            byte_size: non_neg_integer() | nil,
            attrs: map(),
            metadata: map()
          }

    @doc "Build draft blob attributes from public BlobIO call options."
    def new(opts) when is_list(opts) do
      %__MODULE__{
        key: Keyword.get_lazy(opts, :key, &AshStorage.generate_key/0),
        filename: Keyword.fetch!(opts, :filename),
        content_type: Keyword.get(opts, :content_type, "application/octet-stream"),
        checksum: Keyword.get(opts, :checksum),
        byte_size: Keyword.get(opts, :byte_size),
        attrs: Keyword.get(opts, :blob_attrs, %{}),
        metadata: Keyword.get(opts, :metadata, %{})
      }
    end
  end

  defmodule LayerFinalization do
    @moduledoc """
    Ephemeral layer state carried from write preparation to post-create hooks.

    Layers can store runtime-only state here while preparing a write, then read
    it from their `write_finalized/2` callback after the blob row exists. The
    state is not persisted in blob metadata and may contain sensitive material,
    so it should not be logged or exposed.
    """

    defstruct [:layer_id, :state]

    @type t :: %__MODULE__{
            layer_id: String.t(),
            state: term()
          }
  end
end
