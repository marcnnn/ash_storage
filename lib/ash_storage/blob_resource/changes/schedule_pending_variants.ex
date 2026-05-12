defmodule AshStorage.BlobResource.Changes.SchedulePendingVariants do
  @moduledoc """
  Re-enqueues the lowest still-pending variant tier for a blob.

  This action is intended for cron-driven recovery. It is idempotent because
  the workers ignore entries that are no longer pending.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, blob ->
      AshStorage.VariantScheduler.recover(blob)
      {:ok, blob}
    end)
  end
end
