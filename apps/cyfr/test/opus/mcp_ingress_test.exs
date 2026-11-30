# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.MCPIngressTest do
  # The CLI/MCP ingress is data-driven: a profile roots the execution
  # under its consent, no profile refuses with consent guidance (nothing
  # runs), and selection never guesses. A rooted run runs on the
  # runtime, and the authority it roots under is the one its runner's
  # attach was handed, read on the suite's wire.
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Cyfr.Test.{RuntimeService, TwoServices}
  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures

  @node "r:local.ingress-math"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    test_path = Path.join(System.tmp_dir!(), "mcp_ingress_#{:rand.uniform(100_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    ctx = %Context{
      user_id: "ingress_user_#{:rand.uniform(100_000)}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:execute]),
      authenticated: true,
      request_id: "req_ingress",
      origin: :interactive
    }

    admin_ctx = Sanctum.TestContext.local()

    {:ok, component} =
      Compendium.Registry.publish_bytes(
        admin_ctx,
        Cyfr.Test.Guests.wasm(:reagent),
        %{
          name: "ingress-math",
          version: "0.1.0",
          description: "MCP ingress test reagent"
        },
        unit_files: Cyfr.Test.Guests.unit_files(:reagent)
      )

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx, component: component}
  end

  # The authorities the runs attached since the test began watching the
  # suite's wire entered with, oldest first.
  defp entered do
    for %{callback: :attach, fields: %{execution_id: id}} <- TwoServices.calls(),
        do: TwoServices.entered(id)
  end

  defp limits_map do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 5,
      "batch_timeout" => "1m"
    }
  end

  defp seed_profile(ctx, component, overrides \\ []) do
    profile_id = Keyword.get(overrides, :id, "prof-ingress")
    label = Keyword.get(overrides, :label, "default")

    blob =
      Jason.encode!(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          @node => %{"limits" => limits_map(), "edges" => %{"@ingress" => %{}}}
        }
      })

    profile = %{
      id: profile_id,
      kind: :owner,
      source_ref: @node,
      label: label,
      status: :active
    }

    :ok =
      ConsentFixtures.seed_head!(ctx, profile, %{
        id: "consent-#{profile_id}",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-ingress",
        commit_digest: "sha256:commit-ingress",
        resolved_policy: blob,
        activation: %{@node => Keyword.get(overrides, :digest, component.release_digest)},
        vault_refs: []
      })
  end

  defp run(ctx, args) do
    Opus.Provider.handle(
      "execution",
      ctx,
      Map.merge(
        %{
          "action" => "run",
          "reference" => "#{@node}:0.1.0",
          "function" => "api#run",
          "args" => %{}
        },
        args
      )
    )
  end

  test "no profile refuses with consent guidance — nothing runs", %{ctx: ctx} do
    TwoServices.watch!()
    signal = {:consent_required, %{cause: :no_grant, ref: @node}}
    assert run(ctx, %{}) == {:error, signal}

    assert Prima.ConsentSignal.message(signal) ==
             "Consent required: #{@node} has not been granted — grant it to run it"

    assert entered() == []
  end

  test "a profile roots the execution under its consent", %{ctx: ctx, component: component} do
    TwoServices.watch!()
    seed_profile(ctx, component)

    assert {:ok, %{status: "completed", result: %{"ran" => true}}} = run(ctx, %{})

    assert [%{profile_id: "prof-ingress"}] = entered()
  end

  test "an explicit selector that matches nothing surfaces, never falls back", %{
    ctx: ctx,
    component: component
  } do
    TwoServices.watch!()
    seed_profile(ctx, component)

    assert {:error, message} = run(ctx, %{"profile" => "nope"})
    assert message =~ "profile_not_found: nope"
    assert entered() == []
  end

  test "two active owner profiles are ambiguous, never guessed", %{
    ctx: ctx,
    component: component
  } do
    seed_profile(ctx, component)
    seed_profile(ctx, component, id: "prof-ingress-2", label: "work")

    assert {:error, message} = run(ctx, %{})
    assert message =~ "profile_ambiguous"
    assert message =~ "prof-ingress"

    TwoServices.watch!()
    assert {:ok, %{status: "completed"}} = run(ctx, %{"profile" => "work"})
    assert [%{profile_id: "prof-ingress-2"}] = entered()
  end

  test "consent drift surfaces the consent_required payload", %{ctx: ctx, component: component} do
    seed_profile(ctx, component, digest: "sha256:stale-grant")

    assert {:error, {:consent_required, payload}} = run(ctx, %{})
    assert %{profile_id: "prof-ingress", current_revision: 1} = payload
  end

  test "run_stream roots under the profile too", %{ctx: ctx, component: component} do
    TwoServices.watch!()
    seed_profile(ctx, component)

    assert {:ok, %{execution_id: id, stream_url: _}} =
             Opus.Provider.handle("execution", ctx, %{
               "action" => "run_stream",
               "reference" => "#{@node}:0.1.0",
               "function" => "api#run",
               "args" => %{}
             })

    wait_until(fn -> TwoServices.entered(id) != nil end, 30_000, "the run's attach")
    assert %{profile_id: "prof-ingress"} = TwoServices.entered(id)

    # The stream's run is not this test's to end: it closes on its own, its
    # attempt stops, and every runner exit the service reports is answered,
    # so none of it reaches the store after this test's owner has gone.
    wait_until(fn -> closed?(id) end, 30_000, "the streamed run to close")
    wait_until(fn -> Opus.Attempt.whereis(id) == nil end, 30_000, "its attempt to stop")
    :ok = RuntimeService.await_reports()
  end

  defp closed?(id) do
    Arca.Repo.get!(Arca.Schemas.Execution, id).status in Arca.Schemas.Execution.terminal_statuses()
  end
end
