defmodule AshStorage.BlobResource.Changes.CompleteVariant do
  @moduledoc """
  Atomically updates one pending variant status.

  The PostgreSQL path mirrors `CompleteAnalysis`: it updates only the nested
  variant status and clears `pending_variants` once no pending entries remain.
  Non-SQL data layers fall back to an in-memory metadata update.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @pending_key "__pending_variants__"

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      variant_name = Ash.Changeset.get_argument(changeset, :variant_name)
      status = Ash.Changeset.get_argument(changeset, :status)

      {metadata, pending?} = update_metadata(changeset.data, variant_name, status)

      changeset
      |> Ash.Changeset.force_change_attribute(:metadata, metadata)
      |> then(fn changeset ->
        if pending? do
          changeset
        else
          Ash.Changeset.force_change_attribute(changeset, :pending_variants, false)
        end
      end)
    end)
  end

  @impl true
  def atomic(changeset, _opts, _context) do
    if Ash.DataLayer.data_layer(changeset.resource) == AshPostgres.DataLayer do
      do_atomic(changeset)
    else
      do_non_atomic(changeset)
    end
  end

  defp do_non_atomic(changeset) do
    variant_name = Ash.Changeset.get_argument(changeset, :variant_name)
    status = Ash.Changeset.get_argument(changeset, :status)
    {metadata, pending?} = update_metadata(changeset.data, variant_name, status)

    atomics = %{metadata: {:atomic, metadata}}

    if pending? do
      {:atomic, atomics}
    else
      {:atomic, Map.put(atomics, :pending_variants, {:atomic, false})}
    end
  end

  defp do_atomic(changeset) do
    variant_name = Ash.Changeset.get_argument(changeset, :variant_name)
    status = Ash.Changeset.get_argument(changeset, :status)

    updated_metadata =
      Ash.Expr.expr(
        fragment(
          "jsonb_set(coalesce(?, '{}'), ?::text[], to_jsonb(?::text))",
          metadata,
          ^[@pending_key, variant_name, "status"],
          ^status
        )
      )

    {:atomic,
     %{
       metadata: {:atomic, updated_metadata},
       pending_variants:
         {:atomic,
          Ash.Expr.expr(
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_each(jsonb_set(coalesce(?, '{}'), ?::text[], to_jsonb(?::text))->?) AS v WHERE v.value->>'status' = 'pending')",
              metadata,
              ^[@pending_key, variant_name, "status"],
              ^status,
              ^@pending_key
            )
          )}
     }}
  end

  defp update_metadata(blob, variant_name, status) do
    metadata = blob.metadata || %{}
    pending_variants = Map.get(metadata, @pending_key, %{})
    updated_variants = put_in(pending_variants, [variant_name, "status"], status)
    updated_metadata = Map.put(metadata, @pending_key, updated_variants)

    pending? =
      Enum.any?(updated_variants, fn {_name, info} ->
        info["status"] == "pending"
      end)

    {updated_metadata, pending?}
  end
end
