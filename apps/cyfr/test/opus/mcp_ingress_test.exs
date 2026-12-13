# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.MCPIngressTest do
  # The CLI/MCP ingress: a published reagent runs at once, rooted on its
  # manifest and naming no profile. A rooted run runs on the runtime, and
  # the authority it roots under is the one its runner's attach was
  # handed, read on the suite's wire.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Sanctum.Context

  @node "r:local.ingress-math"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "mcp_ingress_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      user_id: "ingress_user_#{:rand.uniform(100_000)}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:execute]),
      authenticated: true,
      request_id: "req_ingress",
      origin: :interactive
    }

    admin_ctx = Sanctum.TestContext.local()

    {:ok, entry} =
      Compendium.Registry.publish_bytes(
        admin_ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{name: "ingress-math", version: "0.1.0", description: "MCP ingress test reagent"},
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, entry: entry}
  end

  # The authorities the runs attached since the test began watching the
  # suite's wire entered with, oldest first.
  defp entered do
    for %{callback: :attach, fields: %{execution_id: id}} <- TwoServices.calls(),
        do: TwoServices.entered(id)
  end

  defp run(ctx) do
    Opus.Provider.handle("execution", ctx, %{
      "action" => "run",
      "reference" => "#{@node}:0.1.0",
      "function" => "api#run",
      "args" => %{}
    })
  end

  test "a published reagent runs at once, rooted on its manifest", %{ctx: ctx, entry: entry} do
    TwoServices.watch!()
    digest = entry.release_digest

    assert {:ok, %{status: "completed", result: %{"ran" => true}}} = run(ctx)

    assert [%Prima.Authority{source_ref: @node, activation: %{@node => ^digest}}] = entered()
  end

  test "run_stream roots on the manifest too", %{ctx: ctx} do
    TwoServices.watch!()

    assert {:ok, %{execution_id: id, stream_url: _}} =
             Opus.Provider.handle("execution", ctx, %{
               "action" => "run_stream",
               "reference" => "#{@node}:0.1.0",
               "function" => "api#run",
               "args" => %{}
             })

    wait_until(fn -> TwoServices.entered(id) != nil end, 30_000, "the run's attach")
    assert %Prima.Authority{source_ref: @node} = TwoServices.entered(id)

    # The stream's run is not this test's to end: it closes on its own, its
    # attempt stops, and every runner exit the service reports is answered,
    # so none of it reaches the store after this test's owner has gone.
    wait_until(fn -> closed?(id) end, 30_000, "the streamed run to close")

    wait_until(
      fn -> Opus.Attempt.whereis(ctx.instance, id) == nil end,
      30_000,
      "its attempt to stop"
    )

    :ok = RuntimeService.await_reports()
  end

  defp closed?(id) do
    Arca.Repo.get!(Arca.Schemas.Execution, id).status in Arca.Schemas.Execution.terminal_statuses()
  end
end
