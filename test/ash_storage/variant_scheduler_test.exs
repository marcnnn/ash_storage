defmodule AshStorage.VariantSchedulerTest do
  use AshStorage.RepoCase, async: false
  use Oban.Testing, repo: AshStorage.TestRepo

  @moduletag :oban

  alias AshStorage.Test.{PgBlob, PgPost}

  @variant_worker AshStorage.Test.PgBlob.RunPendingVariantWorker
  @variants_worker AshStorage.Test.PgBlob.RunPendingVariantsWorker

  setup do
    AshStorage.Service.Test.reset!()
    :ok
  end

  defp create_post!(title \\ "test post") do
    PgPost
    |> Ash.Changeset.for_create(:create, %{title: title})
    |> Ash.create!()
  end

  defp attach!(post, content \\ "hello world") do
    {:ok, %{blob: blob}} =
      AshStorage.Operations.attach(post, :cover_image, content,
        filename: "test.txt",
        content_type: "text/plain"
      )

    blob
  end

  defp complete_all_at_order!(blob, order) do
    blob = Ash.get!(PgBlob, blob.id)

    blob.metadata["__pending_variants__"]
    |> Enum.filter(fn {_name, info} ->
      info["status"] == "pending" and info["order"] == order
    end)
    |> Enum.reduce(blob, fn {name, _info}, blob ->
      Ash.update!(blob, %{variant_name: name, status: "complete"}, action: :complete_variant)
    end)
  end

  describe "schedule_next (tier advancement on completion)" do
    test "completing all order=0 units enqueues the order=1 unit" do
      post = create_post!()
      blob = attach!(post)

      AshStorage.TestRepo.delete_all(Oban.Job)

      blob = complete_all_at_order!(blob, 0)

      pending = blob.metadata["__pending_variants__"]

      assert [] =
               Enum.filter(pending, fn {_name, info} ->
                 info["status"] == "pending" and info["order"] == 0
               end)

      {:ok, _} = Ash.update(blob, %{}, action: :schedule_pending_variants)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )
    end

    test "running the last order=0 unit through the worker path enqueues order=1" do
      post = create_post!()
      blob = attach!(post)

      {:ok, _} = Ash.update(blob, %{variant_name: "oban_upper"}, action: :run_pending_variants)
      {:ok, _} = Ash.update(blob, %{variant_name: "oban_reverse"}, action: :run_pending_variants)
      {:ok, _} = Ash.update(blob, %{group: "fast"}, action: :run_pending_variants)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )

      blob = Ash.get!(PgBlob, blob.id)
      assert blob.metadata["__pending_variants__"]["oban_later"]["status"] == "pending"
    end

    test "running only some order=0 units does not enqueue order=1" do
      post = create_post!()
      blob = attach!(post)
      AshStorage.TestRepo.delete_all(Oban.Job)

      {:ok, _} = Ash.update(blob, %{variant_name: "oban_upper"}, action: :run_pending_variants)

      refute_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )
    end
  end

  describe "recover (:schedule_pending_variants cron)" do
    test "advances to the next pending tier once the lowest empties" do
      post = create_post!()
      blob = attach!(post)

      _blob = complete_all_at_order!(blob, 0)
      AshStorage.TestRepo.delete_all(Oban.Job)

      blob = Ash.get!(PgBlob, blob.id)
      {:ok, _} = Ash.update(blob, %{}, action: :schedule_pending_variants)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )
    end
  end

  describe "multi-tier dispatch with groups and solos at multiple orders" do
    test "attach enqueues the order=0 tier but not the order=1 tier" do
      post = create_post!()
      _blob = attach!(post)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_upper"}}
      )

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_reverse"}}
      )

      assert_enqueued(
        worker: @variants_worker,
        args: %{"action_arguments" => %{"group" => "fast"}}
      )

      refute_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )

      refute_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_extra_late"}}
      )

      refute_enqueued(
        worker: @variants_worker,
        args: %{"action_arguments" => %{"group" => "slow"}}
      )
    end

    test "draining order=0 through the worker path fans out the entire order=1 tier" do
      post = create_post!()
      blob = attach!(post)

      AshStorage.TestRepo.delete_all(Oban.Job)

      {:ok, _} = Ash.update(blob, %{variant_name: "oban_upper"}, action: :run_pending_variant)
      {:ok, _} = Ash.update(blob, %{variant_name: "oban_reverse"}, action: :run_pending_variant)
      {:ok, _} = Ash.update(blob, %{group: "fast"}, action: :run_pending_variants)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_extra_late"}}
      )

      assert_enqueued(
        worker: @variants_worker,
        args: %{"action_arguments" => %{"group" => "slow"}}
      )
    end

    test "intermediate completions inside order=0 do not prematurely fan out order=1" do
      post = create_post!()
      blob = attach!(post)

      AshStorage.TestRepo.delete_all(Oban.Job)

      {:ok, _} = Ash.update(blob, %{variant_name: "oban_upper"}, action: :run_pending_variant)
      {:ok, _} = Ash.update(blob, %{variant_name: "oban_reverse"}, action: :run_pending_variant)

      refute_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )

      refute_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_extra_late"}}
      )

      refute_enqueued(
        worker: @variants_worker,
        args: %{"action_arguments" => %{"group" => "slow"}}
      )

      {:ok, _} = Ash.update(blob, %{group: "fast"}, action: :run_pending_variants)

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_later"}}
      )

      assert_enqueued(
        worker: @variant_worker,
        args: %{"action_arguments" => %{"variant_name" => "oban_extra_late"}}
      )

      assert_enqueued(
        worker: @variants_worker,
        args: %{"action_arguments" => %{"group" => "slow"}}
      )
    end
  end
end
