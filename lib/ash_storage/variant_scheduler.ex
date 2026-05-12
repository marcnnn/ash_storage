defmodule AshStorage.VariantScheduler do
  @moduledoc """
  Chooses which Oban variant jobs to enqueue.

  Variants without a group run as one job per variant. Variants with the same
  `group` run serially inside one group job. The `order` value gates dispatch
  into tiers: lower-order jobs are enqueued first, and the next tier is only
  enqueued after the current tier has no pending variants left.
  """

  @pending_key "__pending_variants__"

  @doc "Enqueue the lowest-order tier from an attachment definition."
  def schedule_initial(blob, attachment_def) do
    attachment_def.variants
    |> Kernel.||([])
    |> oban_units_from_dsl()
    |> dispatch_lowest_tier(blob)
  end

  @doc "After a variant completes, enqueue the next tier when this tier is drained."
  def schedule_next(blob, completed_order) when is_integer(completed_order) do
    pending = pending_entries(blob)

    if Enum.any?(pending, fn {_name, info} -> info["order"] == completed_order end) do
      :ok
    else
      pending
      |> Enum.filter(fn {_name, info} -> info["order"] > completed_order end)
      |> oban_units_from_metadata()
      |> dispatch_lowest_tier(blob)
    end
  end

  @doc "Re-fan-out the lowest still-pending tier for cron-driven recovery."
  def recover(blob) do
    blob
    |> pending_entries()
    |> oban_units_from_metadata()
    |> dispatch_lowest_tier(blob)
  end

  defp pending_entries(blob) do
    blob.metadata
    |> Kernel.||(%{})
    |> Map.get(@pending_key, %{})
    |> Enum.filter(fn {_name, info} -> info["status"] == "pending" end)
  end

  defp oban_units_from_dsl(variant_defs) do
    variant_defs
    |> Enum.filter(&(&1.generate == :oban))
    |> Enum.flat_map(fn variant_def ->
      order = variant_def.order || 0

      case variant_def.group do
        nil -> [{:variant, to_string(variant_def.name), order}]
        group -> [{:group, to_string(group), order}]
      end
    end)
    |> Enum.uniq()
  end

  defp oban_units_from_metadata(entries) do
    entries
    |> Enum.flat_map(fn {name, info} ->
      order = info["order"] || 0

      case info["group"] do
        nil -> [{:variant, name, order}]
        group -> [{:group, to_string(group), order}]
      end
    end)
    |> Enum.uniq()
  end

  defp dispatch_lowest_tier([], _blob), do: :ok

  defp dispatch_lowest_tier(units, blob) do
    min_order = units |> Enum.map(&elem(&1, 2)) |> Enum.min()

    units
    |> Enum.filter(&(elem(&1, 2) == min_order))
    |> Enum.each(&enqueue(blob, &1))

    :ok
  end

  defp enqueue(blob, {:variant, name, _order}) do
    AshOban.run_trigger(blob, :run_pending_variant, action_arguments: %{variant_name: name})
  end

  defp enqueue(blob, {:group, name, _order}) do
    AshOban.run_trigger(blob, :run_pending_variants, action_arguments: %{group: name})
  end
end
