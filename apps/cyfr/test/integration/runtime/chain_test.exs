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
  alias Prima.Authority.{Blob, Budget}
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
    {:ok, _target_entry} =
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

    {:ok, ctx: ctx, root: root_entry}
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

  describe "admit_child/5" do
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

    # A child inherits the grant its parent's attempt stores, and is
    # admitted under that attempt, asked for under a key of its own as a
    # runner asks: the parent is a real row, a root holding `auth`'s
    # reservation.
    defp child_opts(ctx, auth, overrides \\ []) do
      parent = Cyfr.Test.AttemptFixtures.lineage!(ctx, %{authority: auth})

      Keyword.merge(
        [
          ctx: Context.enter_guest(ctx),
          parent_execution_id: parent.parent_execution_id,
          attempt: parent.attempt,
          activation_digest: @root_activation,
          child_key: "key_#{System.unique_integer([:positive])}"
        ],
        overrides
      )
    end

    test "an invoke no edge of the caller's manifest declares is refused, and nothing runs", %{
      ctx: ctx
    } do
      auth = authority_with_edges(%{})
      opts = child_opts(ctx, auth)

      assert {:error, {:invoke_denied, :edge_only}} =
               Opus.admit_child(auth, "#{@target_node}:0.1.0", nil, @run, opts)

      refute Arca.Repo.get_by(Arca.Schemas.Execution,
               parent_execution_id: opts[:parent_execution_id]
             )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a declared edge whose target no longer resolves is refused at its admission, " <>
           "with no remediation",
         %{ctx: ctx} do
      auth = authority_with_edges(%{"r:local.gone" => %{}})

      assert {:error, {:not_found, {:entry, "r:local.gone:1.0.0"}}} =
               Opus.admit_child(auth, "r:local.gone:1.0.0", nil, @run, child_opts(ctx, auth))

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
      assert authority.chain == [@root_node, @target_node]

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
      # A child carries its root's activation digest, no graph.
      assert row.activation_digest == @root_act
      assert row.activation_graph == nil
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

      # Its close posted again, as a runner posts a close whose answer was
      # lost, gives back nothing more: a sibling admitted since keeps its
      # slot and its charge row.
      assert {:ok, sibling} = CallerHost.admit_child(host, "#{@target_node}:0.1.0")
      assert [^child_id, sibling_id] = admitted(host.execution_id)
      assert {:error, "ended", _fields} = CallerHost.call(child, :fail, %{"outcome" => outcome})
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 1

      assert {:ok, [%{holder_execution_id: ^sibling_id}]} =
               Arca.BudgetReservations.charges(Context.actor(ctx), auth.budget.id)

      assert ^sibling_id = release!(host, sibling)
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

  describe "admit_child/5 and the invoke budget" do
    test "a child under its parent's attempt holds a row, taken at its admission and given back at its close",
         %{ctx: ctx} do
      auth = %{authority_with_edges(%{@target_node => %{}}) | budget: Budget.new(1)}
      host = fork!(ctx, auth)
      actor = Context.actor(ctx)

      assert {:ok, admitted} = CallerHost.admit_child(host, "#{@target_node}:0.1.0")
      assert [child_id] = admitted(host.execution_id)
      assert %{charged: 1} = Arca.BudgetReservations.lookup(actor, auth.budget.id)

      assert {:ok, [%{holder_execution_id: ^child_id}]} =
               Arca.BudgetReservations.charges(actor, auth.budget.id)

      assert ^child_id = release!(host, admitted)
      wait_until(fn -> Sanctum.TestContext.invoke_budget(auth).in_flight == 0 end, 5_000)
      assert %{charged: 0} = Arca.BudgetReservations.lookup(actor, auth.budget.id)
      assert {:ok, []} = Arca.BudgetReservations.charges(actor, auth.budget.id)

      # A full reservation refuses the next child and gives the slot back.
      :ok =
        Arca.BudgetReservations.charge(
          actor,
          auth.budget.id,
          %{id: "other", attempt: host.attempt, holder_execution_id: nil},
          1
        )

      assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
               Opus.admit_child(auth, "#{@target_node}:0.1.0", nil, @run,
                 ctx: Context.enter_guest(ctx),
                 parent_execution_id: host.execution_id,
                 attempt: host.attempt,
                 activation_digest: @root_act,
                 child_key: "key_#{System.unique_integer([:positive])}"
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

      Cyfr.Test.StoreRefusal.expire_holds!()

      assert {:error, _} =
               Opus.admit_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx, auth,
                   parent_execution_id: root.id,
                   attempt: root_attempt.attempt
                 )
               )

      refute Arca.Repo.get_by(Arca.Schemas.Execution, parent_execution_id: root.id)
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end
  end
end
