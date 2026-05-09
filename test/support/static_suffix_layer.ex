defmodule AshStorage.Test.StaticSuffixLayer do
  @moduledoc false
  @behaviour AshStorage.BlobIO.Layer

  alias AshStorage.BlobIO.Layer

  @impl true
  def layer_id(opts), do: "static-suffix-#{Keyword.fetch!(opts, :suffix)}"

  @impl true
  def write(write, opts) do
    suffix = Keyword.fetch!(opts, :suffix)

    {:ok,
     write
     |> Layer.put_metadata(layer_id(opts), %{"suffix" => suffix})
     |> Map.put(:data, write.data <> suffix)}
  end

  @impl true
  def read(read, opts) do
    suffix = Keyword.fetch!(opts, :suffix)

    {:ok, %{read | data: String.replace_suffix(read.data, suffix, "")}}
  end
end
