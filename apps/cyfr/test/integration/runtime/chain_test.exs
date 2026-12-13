# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.ChainTest do
  # Runs under the authority `Opus.Admission` decides (whose own
  # cases are `Opus.AdmissionTest`), built from the manifests of real
  # published reagents (the suite's guests). What a run entered with is
  # the authority its runner was handed, at its attach or at its
  # admission, read on the suite's wire.
  use ExUnit.Case, async: false

  import Prima.Test.Wait, only: [wait_until: 2]

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Cyfr.Test.{CallerHost, TwoServices}
  alias Sanctum.Context

  # Activation digests as the resolver spells them; an assignment carries
  # nothing else.
  @root_act Prima.Digest.sha256("root-act")
  @root_activation Prima.Digest.sha256("root-activation")

  # The call every run here makes: the reagent guest's `api#run`.
  @run %{"function" => "api#run", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path = Path.join(System.tmp_dir!(), "runtime_chain_test_#{:rand.uniform(100_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # A person running a reagent: its runs are interactive.
    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
      via: :screen,
      user_id: "chain_test_user_#{:rand.uniform(100_000)}",
      athanor_id: Sanctum.TestContext.athanor_id(),
      scope: :athanor,
      permissions: MapSet.new([:execute]),
      authenticated: true,
      origin: :interactive
    }

    Sanctum.TestContext.ready!(ctx.athanor_id)
    admin_ctx = Sanctum.TestContext.local()

    {:ok, root_entry} =
      publish!(admin_ctx, %{
        name: "chain-root",
        version: "0.1.0",
        description: "Chain root test reagent"
      })

    # Give the target a distinct manifest digest so the call cannot match self-invocation.
    {:ok, target_entry} =
      publish!(admin_ctx, %{
        name: "chain-target",
        version: "0.1.0",
        description: "Chain target test reagent",
        manifest:
          Jason.encode!(%{
            "name" => "chain-target",
            "version" => "0.1.0",
            "caps" => %{"tools" => ["entry.search"]}
          })
      })

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx, root: root_entry, target: target_entry}
  end

  @root_node "r:local.chain-root"
  @target_node "r:local.chain-target"

  # The reagent guest published under `metadata`, its WIT folder with it.
  defp publish!(ctx, metadata) do
    Compendium.Registry.publish_bytes(ctx, Cyfr.Test.Guests.wasm(:reagent), metadata,
      unit_files: Cyfr.Test.Guests.unit_files(:reagent)
    )
  end

  # The authority the run `execution_id` was handed.
  defp entered!(execution_id) do
    assert %Authority{} = authority = TwoServices.entered(execution_id)
    authority
  end

  # The children admitted for the reagent `parent_id`, as the answers to
  # its admissions crossed the suite's wire, oldest first.
  defp admitted(parent_id) do
    for %{
          callback: :admit_child,
          fields: %{execution_id: ^parent_id},
          answer: %{"ok" => %{"assignment" => token}}
        } <- TwoServices.calls(),
        {:ok, %{execution_id: sent}} <- [Prima.Assignment.read(token)],
        {:ok, {_cyfr, id}} <- [Prima.Instance.Wire.decode(sent)],
        do: id
  end

  defp limits_map do
    %{
      "timeout" => "1m",
      "max_memory_bytes" => 67_108_864,
      "max_request_size" => 1_048_576,
      "max_response_size" => 5_242_880,
      "rate_limit" => %{"requests" => 100, "window" => "1m"},
      "max_concurrent_tasks" => 5
    }
  end

  defp blob_json(edges) do
    extra_nodes =
      edges
      |> Map.keys()
      |> Map.new(fn target -> {target, %{"limits" => limits_map(), "edges" => %{}}} end)

    map = %{
      "canonical" => "jcs-1",
      "nodes" =>
        Map.merge(
          %{
            @root_node => %{
              "limits" => limits_map(),
              "edges" => Map.merge(%{"@ingress" => %{}}, edges)
            }
          },
          extra_nodes
        )
    }

    Jason.encode!(map)
  end

  # A reagent's attempt under `auth`, attached by a runner of the worker
  # service's group. The transition inputs its children are stepped with
  # are the attempt's.
  defp fork!(ctx, auth, opts \\ []) do
    CallerHost.attached!(
      [
        ctx: ctx,
        authority: auth,
        entry_ref: "r:local.chain-fork:0.1.0",
        activation_digest: @root_act
      ] ++ opts
    )
  end

  # A child CYFR admitted is handed to the runner the attempt presents,
  # which is no process: it gives the child back by the key it was admitted
  # under, as a runner that cannot start one does, which closes it failed
  # and releases what it held.
  defp release!(host, admitted) do
    child = Cyfr.Test.HostCaller.child(host, admitted)

    assert {:ok, true} =
             CallerHost.call(host, :release_child, %{
               "child_key" => Arca.Repo.get!(Arca.Schemas.Execution, child.execution_id).child_key
             })

    child.execution_id
  end

  describe "run_root/4" do
    test "roots an execution under the authority its manifest builds, with its graph", %{
      ctx: ctx,
      root: root
    } do
      execution_id = "exec_chain_root_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root(ctx, "#{@root_node}:0.1.0", @run, execution_id: execution_id)

      authority = entered!(execution_id)
      assert authority.cursor == {:bound, @root_node}

      row = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert row.activation_digest != nil
      assert Jason.decode!(row.activation_graph) == %{@root_node => root.release_digest}
      assert Prima.Digest.sha256(row.activation_graph) == row.activation_digest
    end
  end

  describe "run_root_edge/5" do
    # A tincture declaring the target its static dependency: the route's
    # root, by its name-level reference.
    setup do
      admin = Sanctum.TestContext.local()
      unit = Prima.EntryPath.version_dir("t", "local", "chain-frame", "0.1.0")

      Arca.Test.UnitFixtures.lay_unit!(admin, unit, [
        {"cyfr-manifest.json",
         Jason.encode!(%{
           "tincture" => %{"entry" => "index.html"},
           "dependencies" => %{"static" => [@target_node]}
         })},
        {"index.html", "<html></html>"}
      ])

      {:ok, _} = Compendium.Registry.register_from_arca(admin, unit)
      {:ok, frame: "t:local.chain-frame"}
    end

    test "the routed execution row is root-shaped with the activation graph", %{
      ctx: ctx,
      frame: frame
    } do
      execution_id = "exec_route_row_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root_edge(ctx, frame, "#{@target_node}:0.1.0", @run, execution_id: execution_id)

      row = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert row.activation_digest
      assert row.activation_graph
      assert row.parent_execution_id == nil
    end
  end

  describe "run_child/5" do
    defp authority_with_edges(edges) do
      {:ok, blob} = Blob.parse(Jason.decode!(blob_json(edges)))

      {:ok, auth} =
        Authority.root(
          %{source_ref: @root_node, activation: %{@root_node => "sha256:act-root"}},
          blob,
          ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
        )

      auth
    end

    # A child inherits the grant its parent's attempt stores: the parent is
    # a real row.
    # Every hold the store writes from here on has already passed its
    # admission window: the row Sanctum mints for a child is expired before
    # its admission reads it. A trigger, test state gone with the sandbox.
    defp expire_holds! do
      Arca.Repo.query!("""
      CREATE TRIGGER test_expired_hold AFTER INSERT ON budget_charges
      WHEN NEW.admit_by IS NOT NULL
      BEGIN
        UPDATE budget_charges SET admit_by = '2000-01-01T00:00:00.000000Z'
        WHERE reservation_id = NEW.reservation_id AND id = NEW.id;
      END
      """)

      :ok
    end

    defp child_opts(ctx, overrides \\ []) do
      Keyword.merge(
        [
          ctx: Context.enter_guest(ctx),
          parent_execution_id: Cyfr.Test.AttemptFixtures.lineage!(ctx).parent_execution_id,
          root_execution_id: "exec_root_ref",
          activation_digest: @root_activation
        ],
        overrides
      )
    end

    test "a bound child executes under the edge's authority with host lineage", %{
      ctx: ctx,
      target: target
    } do
      auth = authority_with_edges(%{@target_node => %{}})
      execution_id = "exec_chain_child_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_child(
          auth,
          "#{@target_node}:0.1.0",
          nil,
          @run,
          child_opts(ctx, execution_id: execution_id)
        )

      authority = entered!(execution_id)
      assert authority.cursor == {:bound, @target_node}
      assert authority.depth == 1
      assert authority.chain == [@root_node, @target_node]
      assert Map.get(target, :release_digest) != nil

      row = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      # A child carries its root's activation digest, no graph.
      assert row.activation_digest == @root_activation
      assert row.activation_graph == nil
      assert row.parent_execution_id != nil
    end

    test "an invoke no edge of the caller's manifest declares is refused, and nothing runs", %{
      ctx: ctx
    } do
      auth = authority_with_edges(%{})
      execution_id = "exec_chain_undeclared_#{System.unique_integer([:positive])}"

      assert {:error, {:invoke_denied, :edge_only}} =
               Opus.run_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx, execution_id: execution_id)
               )

      assert Arca.Repo.get(Arca.Schemas.Execution, execution_id) == nil
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a declared edge whose target no longer resolves is refused at its admission, " <>
           "with no remediation",
         %{ctx: ctx} do
      auth = authority_with_edges(%{"r:local.gone" => %{}})

      assert {:error, {:not_found, {:entry, "r:local.gone:1.0.0"}}} =
               Opus.run_child(auth, "r:local.gone:1.0.0", nil, @run, child_opts(ctx))

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a reagent executes under the authority its manifest builds", %{ctx: ctx} do
      # A direct run without an authority fails closed, while the authority
      # path executes under the manifest's grant: the manifest is the
      # policy. Reaching the runtime witness proves it.
      admin_ctx = Sanctum.TestContext.local()
      egress = %{"domains" => ["api.example.com"], "methods" => ["GET"], "schemes" => ["https"]}

      {:ok, _cat} =
        publish!(admin_ctx, %{
          name: "chain-cat",
          version: "0.1.0",
          description: "Chain egress test reagent",
          manifest:
            Jason.encode!(%{
              "name" => "chain-cat",
              "version" => "0.1.0",
              "caps" => %{"egress" => egress}
            })
        })

      cat_node = "r:local.chain-cat"

      # Authority-less refusal first: without an authority nothing
      # executes, so the manifest's grant is provably the only policy in
      # play.
      assert {:error, no_authority_error} =
               Opus.Dispatch.run(ctx, "#{cat_node}:0.1.0", @run)

      assert no_authority_error =~ "without an authority is not a thing"

      execution_id = "exec_chain_cat_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root(ctx, "#{cat_node}:0.1.0", @run, execution_id: execution_id)

      authority = entered!(execution_id)
      assert authority.cursor == {:bound, cat_node}
      assert Blob.Edge.domains(authority.resources) == ["api.example.com"]
      assert authority.resources.egress.methods == ["GET"]
    end

    test "a reagent's child is admitted under the edge's authority, with its lineage", %{
      ctx: ctx
    } do
      auth = authority_with_edges(%{@target_node => %{}})
      host = fork!(ctx, auth)
      parent_id = host.execution_id

      # Guest-forged lineage keys ride the args; CYFR takes the child's
      # lineage from the attempt the call is signed for, never from them.
      assert {:ok, admitted} =
               CallerHost.admit_child(host, "#{@target_node}:0.1.0", @run, %{
                 "parent_execution_id" => "exec_forged",
                 "root_execution_id" => "exec_forged_root"
               })

      assert [child_id] = admitted(parent_id)
      authority = entered!(child_id)
      assert authority.cursor == {:bound, @target_node}
      assert authority.depth == 1

      assert ^child_id = release!(host, admitted)

      import Ecto.Query

      rows =
        Arca.Repo.all(
          from(e in Arca.Schemas.Execution,
            where: e.parent_execution_id in [^parent_id, "exec_forged"]
          )
        )

      assert [row] = rows
      assert row.id == child_id
      assert row.parent_execution_id == parent_id
      assert row.root_execution_id != "exec_forged_root"
      assert row.status == "failed"
      assert row.activation_digest == @root_act
    end

    test "an omitted need is rejected when the reagent's node declares needs", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})
      host = fork!(ctx, auth, declared_needs: ["source"])

      assert {:error, "guest_error", %{"type" => "invalid_request"}} =
               CallerHost.admit_child(host, "#{@target_node}:0.1.0")

      assert admitted(host.execution_id) == []
    end

    test "an admitted child charges the budget and releases it when it closes failed", %{
      ctx: ctx
    } do
      auth = authority_with_edges(%{@target_node => %{}})
      host = fork!(ctx, auth)

      assert {:ok, admitted} = CallerHost.admit_child(host, "#{@target_node}:0.1.0")
      assert [child_id] = admitted(host.execution_id)
      assert entered!(child_id).cursor == {:bound, @target_node}
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

      # The runner it was handed to cannot start it, and closes it failed
      # with the child's own keys, as such a runner does.
      child = Cyfr.Test.HostCaller.child(host, admitted)

      outcome =
        Cyfr.Test.AttemptFixtures.outcome(child, "failed", %{
          "error" => "Execution refused: its runner could not start",
          "abandoned" => false
        })

      assert {:ok, message} = CallerHost.call(child, :fail, %{"outcome" => outcome})
      assert is_binary(message)
      wait_until(fn -> Sanctum.TestContext.invoke_budget(auth).in_flight == 0 end, 5_000)
      assert %{status: "failed"} = Arca.Repo.get!(Arca.Schemas.Execution, child_id)
    end

    test "a reagent's emit is answered under the node's authority", %{ctx: ctx} do
      host = fork!(ctx, authority_with_edges(%{}))

      emit = fn event ->
        delta = Cyfr.Test.AttemptFixtures.delta(host, event)
        assert {:ok, [reply]} = CallerHost.call(host, :push_deltas, %{"deltas" => [delta]})
        Jason.decode!(reply)
      end

      assert %{"ok" => true} = emit.(Jason.encode!(%{"note" => "small"}))

      # A non-object event is refused under an authority.
      assert %{"error" => %{"type" => "invalid_request"}} =
               emit.(Jason.encode!(["not", "an", "object"]))
    end
  end

  describe "run_child/5 and the invoke budget" do
    test "a child holds the slot for its run and releases it on return", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      _result =
        Opus.run_child(
          auth,
          "#{@target_node}:0.1.0",
          nil,
          @run,
          child_opts(ctx)
        )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a child under its parent's attempt holds a row, taken before the run and given back after",
         %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})

      {:ok, %{execution: root, attempt: root_attempt}} =
        Arca.Execution.admit(
          ctx.instance,
          %{
            id: "exec_charge_root_#{System.unique_integer([:positive])}",
            reference: "r:local.root:1.0.0",
            function: "api#run",
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            origin: :programmatic
          },
          reservation: %{budget_id: auth.budget.id, cap: 1},
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
        )

      under_root = [
        parent_execution_id: root.id,
        root_execution_id: root.id,
        attempt: root_attempt.attempt
      ]

      _result =
        Opus.run_child(
          auth,
          "#{@target_node}:0.1.0",
          nil,
          @run,
          child_opts(ctx, under_root)
        )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0

      assert %{charged: 0} =
               Arca.BudgetReservations.lookup(Sanctum.Context.actor(ctx), auth.budget.id)

      assert {:ok, []} =
               Arca.BudgetReservations.charges(Sanctum.Context.actor(ctx), auth.budget.id)

      # A full reservation refuses the run and gives the slot back.
      :ok =
        Arca.BudgetReservations.charge(
          Sanctum.Context.actor(ctx),
          auth.budget.id,
          %{id: "other", attempt: root_attempt.attempt, generation: 0, holder_execution_id: nil},
          1
        )

      assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
               Opus.run_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx, under_root)
               )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a hold past its admission window refuses the child before it runs", %{ctx: ctx} do
      auth = authority_with_edges(%{@target_node => %{}})

      {:ok, %{execution: root, attempt: root_attempt}} =
        Arca.Execution.admit(
          ctx.instance,
          %{
            id: "exec_hold_root_#{System.unique_integer([:positive])}",
            reference: "r:local.root:1.0.0",
            function: "api#run",
            user_id: ctx.user_id,
            athanor_id: ctx.athanor_id,
            origin: :programmatic
          },
          reservation: %{budget_id: auth.budget.id, cap: 2},
          grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
          verify: &Sanctum.ExecutionStanding.verify(ctx.instance, &1)
        )

      child_id = Prima.UUID7.execution_id()
      expire_holds!()

      assert {:error, _} =
               Opus.run_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx,
                   parent_execution_id: root.id,
                   root_execution_id: root.id,
                   attempt: root_attempt.attempt,
                   execution_id: child_id
                 )
               )

      assert Arca.Repo.get(Arca.Schemas.Execution, child_id) == nil
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end
  end
end
