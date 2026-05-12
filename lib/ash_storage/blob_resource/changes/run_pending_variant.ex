defmodule AshStorage.BlobResource.Changes.RunPendingVariant do
  @moduledoc """
  Generates one pending variant for a blob.

  Missing or already-finished entries are treated as no-ops so duplicate Oban
  jobs are safe. After completion, the variant scheduler may enqueue the next
  order tier.
  """
  use Ash.Resource.Change

  @pending_key "__pending_variants__"

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, blob ->
      variant_name = Ash.Changeset.get_argument(changeset, :variant_name)
      pending = blob.metadata[@pending_key] || %{}
      info = Map.get(pending, variant_name)

      if is_nil(info) or info["status"] != "pending" do
        {:ok, blob}
      else
        with {:ok, blob} <- generate_one(blob, variant_name, info),
             :ok <- AshStorage.VariantScheduler.schedule_next(blob, info["order"] || 0) do
          {:ok, blob}
        end
      end
    end)
  end

  defp generate_one(blob, variant_name, info) do
    resource = String.to_existing_atom(info["resource"])
    attachment = String.to_existing_atom(info["attachment"])
    name = String.to_existing_atom(variant_name)
    module = String.to_existing_atom(info["module"])
    opts = deserialize_opts(info["opts"] || %{})

    variant_def = %AshStorage.VariantDefinition{
      name: name,
      module: if(opts == [], do: module, else: {module, opts}),
      generate: :oban,
      group: info["group"] && String.to_existing_atom(info["group"]),
      order: info["order"] || 0
    }

    {:ok, attachment_def} = AshStorage.Info.attachment(resource, attachment)

    case AshStorage.VariantGenerator.generate(blob, variant_def, resource, attachment_def) do
      {:ok, _variant_blob} ->
        complete(blob, variant_name, "complete")

      {:error, :not_accepted} ->
        complete(blob, variant_name, "skipped")

      {:error, error} ->
        {:error, error}
    end
  end

  defp complete(blob, variant_name, status) do
    Ash.update(blob, %{variant_name: variant_name, status: status}, action: :complete_variant)
  end

  defp deserialize_opts(opts_map) when is_map(opts_map) do
    Enum.map(opts_map, fn {k, v} -> {String.to_existing_atom(k), v} end)
  end

  defp deserialize_opts(_), do: []
end
