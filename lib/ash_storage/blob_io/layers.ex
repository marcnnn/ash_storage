defmodule AshStorage.BlobIO.Layers do
  @moduledoc """
  Runtime execution helpers for BlobIO layer chains.

  Layer specs are kept as runtime modules/options. Blob records persist only
  layer ids and layer metadata. This module connects those two worlds by
  normalizing specs, ordering reads from persisted metadata, and invoking the
  phase callback when a layer implements it.

  Writes run layers in configured order. Reads run matched persisted layers in
  reverse order, so layer stacks wrap bytes on write and unwrap them on read.
  Write finalization is a post-create write-side phase and runs in configured
  order.
  """

  alias AshStorage.BlobIO.Layer

  @doc """
  Run all layers that implement the given phase callback.

  Missing optional callbacks are skipped. Callback errors are returned
  unchanged. A callback must return the same operation struct type it received;
  returning another shape is reported as `{:error, {:invalid_layer_return, ...}}`.
  """
  def run(phase, context) when is_atom(phase) do
    context.layers
    |> order_for_phase(phase)
    |> Enum.reduce_while({:ok, context}, fn layer_spec, {:ok, context} ->
      {module, layer_opts} = normalize_spec!(layer_spec)

      if Code.ensure_loaded?(module) and function_exported?(module, phase, 2) do
        case apply(module, phase, [context, layer_opts]) do
          {:ok, next_context} ->
            if same_context?(context, next_context) do
              {:cont, {:ok, next_context}}
            else
              {:halt, {:error, {:invalid_layer_return, module, phase, next_context}}}
            end

          {:error, _reason} = error ->
            {:halt, error}

          other ->
            {:halt, {:error, {:invalid_layer_return, module, phase, other}}}
        end
      else
        {:cont, {:ok, context}}
      end
    end)
  end

  @doc "Normalize a configured layer or list of layers into a flat list."
  def normalize(nil), do: []
  def normalize([]), do: []
  def normalize(module) when is_atom(module), do: [module]
  def normalize({module, opts}) when is_atom(module) and is_list(opts), do: [{module, opts}]
  def normalize(layers) when is_list(layers), do: layers

  @doc """
  Restrict and order runtime layers according to persisted metadata.

  On reads, persisted layer metadata is the source of truth for which layers
  touched the blob. Runtime configuration supplies the modules and secrets for
  those ids. A persisted id with no configured runtime layer returns a structured
  missing-layer error.
  """
  def order_by_metadata(layers, []), do: {:ok, layers}
  def order_by_metadata(layers, nil), do: {:ok, layers}

  def order_by_metadata(layers, metadata_entries) when is_list(metadata_entries) do
    by_layer_id = Map.new(layers, &{Layer.layer_id(&1), &1})

    metadata_entries
    |> Enum.reduce_while([], fn entry, ordered ->
      id = layer_id(entry)

      case Map.fetch(by_layer_id, id) do
        {:ok, layer} -> {:cont, [layer | ordered]}
        :error -> {:halt, {:error, {:missing_blob_io_layer, id}}}
      end
    end)
    |> case do
      {:error, _reason} = error -> error
      ordered -> {:ok, Enum.reverse(ordered)}
    end
  end

  defp order_for_phase(layers, :read), do: Enum.reverse(layers)
  defp order_for_phase(layers, _phase), do: layers

  defp normalize_spec!(module) when is_atom(module), do: {module, []}
  defp normalize_spec!({module, opts}) when is_atom(module) and is_list(opts), do: {module, opts}

  defp same_context?(context, next_context), do: context.__struct__ == next_context.__struct__

  defp layer_id(%{"layer_id" => layer_id}), do: layer_id
  defp layer_id(%{layer_id: layer_id}), do: to_string(layer_id)
end
