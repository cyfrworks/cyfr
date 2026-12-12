# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ModelCatalogTest do
  # The loader's answer for a context that names no athanor: there is no
  # catalogue to run or to keep, so the caller hears `:unavailable` at
  # once — not a task that raises on the keep and a deadline waited out.
  # Not async: a test points the worker services at a listener of its own.
  use ExUnit.Case, async: false

  alias Cyfr.Test.ScriptedWorker

  setup do
    Arca.Cache.init()
    :ok
  end

  test "a context with no athanor has no catalogue: unavailable, nothing sent, no deadline" do
    ctx = %{Sanctum.TestContext.local() | athanor_id: nil}

    assert :unavailable = PrismWeb.ModelCatalog.load(ctx)
    refute_received {:list_models_result, _tag, _result}
    refute_received {:task_timeout, :models}
  end

  defp athanor, do: "ath_catalog_#{System.unique_integer([:positive])}"

  test "a caller's number for a load comes back with its answer" do
    id = athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: id}
    :ok = PrismWeb.ModelCatalog.remember(ctx.instance, id, %{"models" => %{"m" => ["one"]}})

    assert :ok = PrismWeb.ModelCatalog.load(ctx, 7)
    assert_received {:list_models_result, _tag, 7, {:ok, %{"models" => %{"m" => ["one"]}}}}

    assert :ok = PrismWeb.ModelCatalog.load(ctx)
    assert_received {:list_models_result, _tag, {:ok, %{"models" => %{"m" => ["one"]}}}}
  end

  # A asked under the working key, the key rotated, A's list arriving
  # after: a page opened then asks again and does not read A's list.
  test "a listing whose run began before a forget is not kept; one begun after is" do
    id = athanor()
    a = Cyfr.Test.Instances.a()
    kept = fn -> Arca.Cache.get({a.id, {:model_catalog, id}}) end

    began = PrismWeb.ModelCatalog.began(a, id)
    :ok = PrismWeb.ModelCatalog.forget(a, id)
    :ok = PrismWeb.ModelCatalog.remember(a, id, %{"models" => %{"m" => ["old key's"]}}, began)
    assert kept.() == :miss

    began = PrismWeb.ModelCatalog.began(a, id)
    :ok = PrismWeb.ModelCatalog.remember(a, id, %{"models" => %{"m" => ["new key's"]}}, began)
    assert kept.() == {:ok, %{"models" => %{"m" => ["new key's"]}}}
  end

  # A page mounts while the reagent worker hangs: the load returns at
  # once, so the page's join is not held past its limit, and the worker's
  # silence arrives later as the listing's error, which is not kept.
  test "a hung worker service holds no load: it answers at once and the listing carries the error" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    hung = %{ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, [hung])

    id = athanor()
    ctx = %{Sanctum.TestContext.local() | athanor_id: id}

    {micros, answer} = :timer.tc(fn -> PrismWeb.ModelCatalog.load(ctx) end)
    assert answer == :ok
    assert micros < 1_000_000

    # Closing the listener drops the status request it holds unanswered,
    # so the run's answer comes now rather than after its two 5 s tries.
    :gen_tcp.close(listener)
    assert_receive {:list_models_result, _tag, {:error, :execution_unavailable}}, 15_000
    assert Arca.Cache.get({ctx.instance.id, {:model_catalog, id}}) == :miss
  end
end
