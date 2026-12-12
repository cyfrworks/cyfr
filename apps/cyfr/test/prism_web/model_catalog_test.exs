# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule PrismWeb.ModelCatalogTest do
  # The loader's answer for a context that names no athanor: there is no
  # catalogue to run or to keep, so the caller hears `:unavailable` at
  # once — not a task that raises on the keep and a deadline waited out.
  # Not async: a test points the worker services at a listener of its own.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{RuntimeService, ScriptedWorker}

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

  # A worker service that accepts and never answers: the walk's hung
  # worker, as the loader meets it.
  defp hung_worker do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 128])

    {:ok, port} = :inet.port(listener)
    hung = %{ScriptedWorker.endpoint() | url: "http://127.0.0.1:#{port}"}
    Prima.Test.Env.put_app_env(:cyfr, :locus_runtime_workers, [hung])
    listener
  end

  # The status request the listing sends, taken and left unanswered.
  defp status_request!(listener, timeout) do
    {:ok, socket} = :gen_tcp.accept(listener, timeout)
    {:ok, request} = :gen_tcp.recv(socket, 0, 1_000)
    assert String.starts_with?(request, "POST " <> Prima.WorkerWire.worker_route(:status) <> " ")
    socket
  end

  defp kept(ctx), do: Arca.Cache.get({ctx.instance.id, {:model_catalog, ctx.athanor_id}})

  defp catalogue_ctx, do: %{Sanctum.TestContext.local() | athanor_id: athanor()}

  # A page stands in as a process that asks and waits; it goes away as a
  # LiveView does, with a shutdown.
  defp open_page(ctx) do
    test = self()

    spawn(fn ->
      send(test, {:loaded, self(), PrismWeb.ModelCatalog.load(ctx)})

      receive do
        :never -> :ok
      end
    end)
  end

  defp close_page(page) do
    ref = Process.monitor(page)
    Process.exit(page, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, :process, ^page, _}, 1_000
  end

  # The listing runs of `pages` still under the console's task supervisor.
  defp runs_of(pages) do
    for run <- Task.Supervisor.children(Prism.TaskSupervisor),
        {:dictionary, meta} <- [Process.info(run, :dictionary)],
        [page | _] <- [meta[:"$callers"]],
        page in pages,
        do: run
  end

  # A page mounts while the reagent worker hangs: the load returns at
  # once, so the page's join is not held past its limit, and the worker's
  # silence arrives later as the listing's error, which is not kept.
  test "a hung worker service holds no load: it answers at once and the listing carries the error" do
    listener = hung_worker()
    ctx = catalogue_ctx()

    {micros, answer} = :timer.tc(fn -> PrismWeb.ModelCatalog.load(ctx) end)
    assert answer == :ok
    assert micros < 1_000_000

    # Closing the listener drops the status request it holds unanswered,
    # so the run's answer comes now rather than after its two 5 s tries.
    :gen_tcp.close(listener)
    assert_receive {:list_models_result, _tag, {:error, :execution_unavailable}}, 15_000
    assert kept(ctx) == :miss
  end

  # The worker stays silent through the run's whole wait, both tries of
  # its status request, as the walk's paused worker did.
  test "a worker that stays silent through both tries answers the listing's error, not kept" do
    listener = hung_worker()
    ctx = catalogue_ctx()

    {micros, answer} = :timer.tc(fn -> PrismWeb.ModelCatalog.load(ctx) end)
    assert answer == :ok
    assert micros < 1_000_000

    first = status_request!(listener, 2_000)
    retry = status_request!(listener, 7_000)
    assert_receive {:list_models_result, _tag, {:error, :execution_unavailable}}, 7_000
    assert kept(ctx) == :miss

    for socket <- [first, retry], do: :gen_tcp.close(socket)
    :gen_tcp.close(listener)
  end

  # A listing run is its page's: a page that goes away mid-listing takes
  # its run with it, and no retry is left asking for nobody.
  test "ten pages closed during a status check leave no listing run" do
    listener = hung_worker()

    pages =
      for _ <- 1..10 do
        page = open_page(catalogue_ctx())
        assert_receive {:loaded, ^page, :ok}, 1_000
        status_request!(listener, 2_000)
        close_page(page)
        page
      end

    wait_until(fn -> runs_of(pages) == [] end, 1_000, "the closed pages' listing runs end")
    :gen_tcp.close(listener)
  end

  # A worker that comes back after the page closed finds no run waiting on
  # it: nothing is listed and nothing is kept for a page no one has open.
  test "a worker resumed after its page closed lists nothing and keeps nothing" do
    Cyfr.Test.Sandbox.setup!()
    pid = RuntimeService.os_pid()
    assert [RuntimeService.endpoint()] == Application.fetch_env!(:cyfr, :locus_runtime_workers)
    assert Opus.available?()
    ctx = catalogue_ctx()

    # kill runs with none of this environment.
    bare = for {name, _} <- System.get_env(), do: {name, nil}
    signal = fn sig -> {_, 0} = System.cmd("kill", [sig, Integer.to_string(pid)], env: bare) end
    resume = fn -> signal.("-CONT") end
    on_exit(resume)
    signal.("-STOP")

    page = open_page(ctx)
    assert_receive {:loaded, ^page, :ok}, 1_000
    wait_until(fn -> length(runs_of([page])) == 1 end, 2_000, "the listing in flight")
    [run] = runs_of([page])
    watch = Process.monitor(run)
    close_page(page)
    resume.()

    assert_receive {:DOWN, ^watch, :process, ^run, _}, 15_000
    assert kept(ctx) == :miss
  end
end
