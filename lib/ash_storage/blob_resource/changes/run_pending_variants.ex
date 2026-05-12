defmodule AshStorage.BlobResource.Changes.RunPendingVariants do
  @moduledoc """
  Runs a named group of pending variants, a single pending variant, or both.

  Group jobs run each pending member serially in one Oban job. Single-variant
  work is delegated to `:run_pending_variant`, keeping completion and tier
  advancement in one place.
  """
  use Ash.Resource.Change

  @pending_key "__pending_variants__"

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, blob ->
      variant_name = Ash.Changeset.get_argument(changeset, :variant_name)
      group = Ash.Changeset.get_argument(changeset, :group)

      case {variant_name, group} do
        {nil, nil} ->
          {:error, :run_pending_variants_requires_variant_name_or_group}

        {variant_name, nil} when is_binary(variant_name) ->
          run_variant(blob, variant_name)

        {nil, group} when is_binary(group) ->
          run_group(blob, group)

        {variant_name, group} when is_binary(variant_name) and is_binary(group) ->
          with {:ok, blob} <- run_group(blob, group) do
            run_variant(blob, variant_name)
          end
      end
    end)
  end

  defp run_group(blob, group) do
    blob
    |> group_members(group)
    |> Enum.reduce_while({:ok, blob}, fn {variant_name, _info}, {:ok, blob} ->
      case run_variant(blob, variant_name) do
        {:ok, blob} -> {:cont, {:ok, blob}}
        {:error, _error} = error -> {:halt, error}
      end
    end)
  end

  defp group_members(blob, group) do
    blob.metadata
    |> Kernel.||(%{})
    |> Map.get(@pending_key, %{})
    |> Enum.filter(fn {_name, info} ->
      info["status"] == "pending" and to_string(info["group"] || "") == group
    end)
  end

  defp run_variant(blob, variant_name) do
    Ash.update(blob, %{variant_name: variant_name}, action: :run_pending_variant)
  end
end
