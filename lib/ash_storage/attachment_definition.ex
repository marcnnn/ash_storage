defmodule AshStorage.AttachmentDefinition do
  @moduledoc "Represents a configured attachment on a resource"
  defstruct [
    :name,
    :type,
    :service,
    :layers,
    :path,
    :dependent,
    :sort,
    :__spark_metadata__,
    analyzers: [],
    variants: []
  ]

  @shared_schema [
    name: [
      type: :atom,
      doc: "The name of the attachment (e.g. `:avatar`, `:documents`).",
      required: true
    ],
    service: [
      type: {:tuple, [:module, :keyword_list]},
      doc:
        "The storage service to use for this attachment, as a `{module, opts}` tuple. Configurable via application config.",
      required: false
    ],
    layers: [
      type: {:list, {:or, [:atom, {:tuple, [:atom, :keyword_list]}]}},
      doc: "BlobIO layers applied to this attachment after any resource-level storage layers.",
      default: []
    ],
    path: [
      type: {:or, [:string, {:fun, 0}, {:fun, 1}, {:fun, 2}, :mfa]},
      doc:
        "The storage key/path to use for new blobs. Functions receive the `AshStorage.BlobIO.BlobContext`, and arity-2 functions also receive the caller source such as the changeset. MFA tuples receive the same contextual arguments before their configured extra arguments.",
      required: false
    ],
    dependent: [
      type: {:one_of, [:purge, :detach, false]},
      doc:
        "What to do with the attachment when the parent record is destroyed. `:purge` deletes the blob and file, `:detach` removes the association, `false` does nothing.",
      default: :purge
    ]
  ]

  @doc false
  def normalize_analyzers(analyzer_defs) do
    Enum.map(analyzer_defs, &AshStorage.AnalyzerDefinition.normalize/1)
  end

  @doc false
  def storage_key(%__MODULE__{path: nil}, _bctx, _source), do: {:ok, AshStorage.generate_key()}

  def storage_key(%__MODULE__{path: path}, _bctx, _source) when is_binary(path) do
    validate_storage_key(path)
  end

  def storage_key(%__MODULE__{path: {mod, fun, args}}, bctx, source)
      when is_atom(mod) and is_atom(fun) and is_list(args) do
    with {:ok, call_args} <- mfa_call_args(mod, fun, args, bctx, source) do
      mod
      |> apply(fun, call_args)
      |> validate_storage_key()
    end
  end

  def storage_key(%__MODULE__{path: path}, bctx, source) when is_function(path, 2) do
    path
    |> then(& &1.(bctx, source))
    |> validate_storage_key()
  end

  def storage_key(%__MODULE__{path: path}, bctx, _source) when is_function(path, 1) do
    path
    |> then(& &1.(bctx))
    |> validate_storage_key()
  end

  def storage_key(%__MODULE__{path: path}, _bctx, _source) when is_function(path, 0) do
    path
    |> then(& &1.())
    |> validate_storage_key()
  end

  defp validate_storage_key(path) when is_binary(path) and path != "", do: {:ok, path}

  defp validate_storage_key(_path) do
    {:error, "attachment path must resolve to a non-empty string"}
  end

  defp mfa_call_args(mod, fun, args, bctx, source) do
    case Code.ensure_loaded(mod) do
      {:module, ^mod} ->
        cond do
          function_exported?(mod, fun, length(args) + 2) -> {:ok, [bctx, source | args]}
          function_exported?(mod, fun, length(args) + 1) -> {:ok, [bctx | args]}
          function_exported?(mod, fun, length(args)) -> {:ok, args}
          true -> {:error, "attachment path MFA does not reference an exported function"}
        end

      _ ->
        {:error, "attachment path MFA module could not be loaded"}
    end
  end

  def has_one_schema, do: @shared_schema

  def has_many_schema do
    @shared_schema ++
      [
        sort: [
          type: :any,
          doc:
            "A sort statement to be applied when the relationship is loaded. e.g. `sort: created_at: :desc`"
        ]
      ]
  end
end
