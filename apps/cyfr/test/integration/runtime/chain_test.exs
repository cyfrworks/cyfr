# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.
Code.require_file("support/caller_host_helper.exs", __DIR__)

defmodule Cyfr.ChainTest do
  # Runs under the authority `Opus.Admission` decides (whose own
  # cases are `Opus.AdmissionTest`), against the in-memory consent
  # source and real published reagents (the suite's guests). What a run
  # entered with is the authority its runner was handed, at its attach or
  # at its admission, read on the suite's wire.
  use ExUnit.Case, async: false

  import Prima.Test.Wait, only: [wait_until: 2]

  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Cyfr.Test.{CallerHost, TwoServices}
  alias Sanctum.Context
  alias Sanctum.Test.ConsentFixtures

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

    # A person running a reagent: its runs are interactive, as the
    # grants this file seeds admit.
    ctx = %Context{
      instance: Arca.Test.SuiteBoot.instance(),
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

  defp blob_json(edges \\ %{}) do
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

  defp profile_summary(overrides \\ %{}) do
    Map.merge(
      %{
        id: "prof-chain",
        kind: :owner,
        source_ref: @root_node,
        label: "default",
        status: :active
      },
      overrides
    )
  end

  defp consent(root_entry, overrides \\ %{}) do
    activation = %{@root_node => root_entry.release_digest}

    Map.merge(
      %{
        id: "consent-chain",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-chain",
        commit_digest: "sha256:commit-chain",
        resolved_policy: blob_json(),
        activation: activation,
        vault_refs: []
      },
      overrides
    )
  end

  defp seed(ctx, profile, consent) do
    :ok = ConsentFixtures.seed_head!(ctx, profile, consent)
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

  describe "run_root/5" do
    test "roots an execution under the loaded authority, guest-planed", %{
      ctx: ctx,
      root: root
    } do
      seed(ctx, profile_summary(), consent(root))
      execution_id = "exec_chain_root_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root(ctx, :default, "#{@root_node}:0.1.0", @run, execution_id: execution_id)

      authority = entered!(execution_id)
      assert authority.profile_id == "prof-chain"
      assert authority.consent_id == "consent-chain"
      assert authority.cursor == {:bound, @root_node}

      row = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert row.activation_digest != nil
      assert Jason.decode!(row.activation_graph) == %{@root_node => root.release_digest}
      assert Prima.Digest.sha256(row.activation_graph) == row.activation_digest
    end
  end

  describe "run_root_edge/5" do
    setup %{ctx: ctx, root: root} do
      blob_with_edge = blob_json(%{@target_node => %{}})

      profile = %{
        id: "prof-route-pub",
        kind: :public,
        source_ref: @root_node,
        label: "public",
        status: :active
      }

      :ok =
        ConsentFixtures.seed_head!(ctx, profile, %{
          id: "consent-route-pub",
          revision: 1,
          scope: :versionless,
          pinned_version: "",
          invoke_mode: :edge_only,
          shape_digest: "sha256:shape-route",
          commit_digest: "sha256:commit-route",
          resolved_policy: blob_with_edge,
          activation: %{@root_node => root.release_digest},
          vault_refs: []
        })

      seed(ctx, profile_summary(), consent(root, %{resolved_policy: blob_with_edge}))
      :ok
    end

    test "the routed execution row is root-shaped with the activation graph", %{ctx: ctx} do
      execution_id = "exec_route_row_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root_edge(ctx, @root_node, "#{@target_node}:0.1.0", @run,
          route: :protected,
          execution_id: execution_id
        )

      row = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
      assert row.activation_digest
      assert row.activation_graph
      assert row.parent_execution_id == nil
      # The row is the SSOT for which consent the turn ran under, for a
      # routed root exactly as for `run_root/5`.
      assert row.profile_id == "prof-chain"
    end

    test "a public route stamps the public profile on the row", %{ctx: ctx} do
      execution_id = "exec_route_pub_row_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root_edge(ctx, @root_node, "#{@target_node}:0.1.0", @run,
          route: :public,
          execution_id: execution_id
        )

      assert %{profile_id: "prof-route-pub"} = Arca.Repo.get(Arca.Schemas.Execution, execution_id)
    end
  end

  describe "run_child/5" do
    defp authority_with_edges(edges) do
      {:ok, blob} = Blob.parse(Jason.decode!(blob_json(edges)))

      profile = %{
        profile_id: "prof-chain",
        consent_id: "consent-chain",
        source_ref: @root_node,
        kind: :owner,
        invoke_mode: :open_inert,
        activation: %{@root_node => "sha256:act-root"}
      }

      {:ok, auth} =
        Authority.root(profile, blob, ceiling: Sanctum.Policy.Ceiling.platform_ceiling())

      auth
    end

    # A child inherits the grant its parent's attempt stores: the parent is
    # a real row.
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

    defp revoked_vault_entry(ctx) do
      id = Prima.UUID7.generate_id("vlt")
      aad = Sanctum.CipherAAD.vault_entry(ctx.athanor_id, id, "")
      {:ok, json} = Sanctum.Vault.Payload.encode_material(%{"api_key" => "sk-gone"}, nil)
      {:ok, sealed} = Sanctum.Cipher.encrypt(ctx.instance, json, aad)

      {:ok, entry} =
        Arca.VaultStorage.put(Sanctum.Context.actor(ctx), %{
          id: id,
          name: "chain-revoked-entry",
          provider_hint: "",
          kind: "api_key",
          field_names: Jason.encode!(["api_key"]),
          sealed_payload: sealed,
          destination: ~s({"hosts":["api.example.com"],"scheme":"https"})
        })

      {:ok, digest} = Sanctum.VaultReader.binding_digest(entry)
      {:ok, _} = Arca.VaultStorage.set_status(Sanctum.Context.actor(ctx), entry.id, "revoked")
      {entry, digest}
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

    test "an off-graph target runs as a zero child, not the caller's authority", %{ctx: ctx} do
      auth = authority_with_edges(%{})
      execution_id = "exec_chain_zero_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_child(
          auth,
          "#{@target_node}:0.1.0",
          nil,
          @run,
          child_opts(ctx, execution_id: execution_id)
        )

      authority = entered!(execution_id)
      assert authority.cursor == :unbound
      assert authority.profile_id == nil
      assert authority.policy == :none
    end

    test "a bound edge whose target no longer resolves is setup_required", %{ctx: ctx} do
      auth = authority_with_edges(%{"r:local.gone" => %{}})

      assert {:error, {:setup_required, payload}} =
               Opus.run_child(auth, "r:local.gone:1.0.0", nil, @run, child_opts(ctx))

      assert payload.profile_id == "prof-chain"
      assert payload.node_ref == "r:local.gone:1.0.0"
      assert payload.reason == :unresolvable_target
    end

    test "a bound edge naming a revoked vault entry is typed setup_required", %{ctx: ctx} do
      # The consented edge is intact but its credential is gone — the
      # "declared need unmet at run" case. The executor must surface the
      # typed term (so the error envelope and the parent-stream event carry
      # the structural cause), never a flattened prose string.
      {entry, digest} = revoked_vault_entry(ctx)

      # The root pin is checked before the vault: the constructed authority
      # needs its profile row, active at the pinned consent, or the run is
      # refused as consent_moved before the entry is looked at.
      {:ok, _} =
        Arca.Test.Writers.put_profile(%{
          id: "prof-chain",
          athanor_id: ctx.athanor_id,
          source_ref: @root_node,
          kind: "owner",
          label: "default",
          status: "active",
          head_consent_id: "consent-chain"
        })

      auth =
        authority_with_edges(%{
          @target_node => %{
            "vault" => %{
              "entry_id" => entry.id,
              "binding_digest" => digest,
              "scope" => "athanor",
              "binding_key" => Blob.binding_key(@root_node, @target_node, nil),
              "destination" => %{"hosts" => ["api.example.com"], "scheme" => "https"},
              "projection" => %{"fields" => %{"api_key" => "api_key"}, "scopes" => []}
            }
          }
        })

      assert {:error, {:setup_required, payload}} =
               Opus.run_child(auth, "#{@target_node}:0.1.0", nil, @run, child_opts(ctx))

      assert payload.profile_id == "prof-chain"
      assert payload.node_ref == "#{@target_node}:0.1.0"
      assert payload.reason == "vault_entry_revoked"
    end

    test "a consented reagent executes under its blob", %{ctx: ctx} do
      # A direct run without an authority fails closed, while the authority
      # path executes under the blob — the blob is the policy. Reaching the
      # runtime witness proves it.
      admin_ctx = Sanctum.TestContext.local()

      {:ok, cat} =
        publish!(admin_ctx, %{
          name: "chain-cat",
          version: "0.1.0",
          description: "Chain egress test reagent"
        })

      cat_node = "r:local.chain-cat"

      blob =
        Jason.encode!(%{
          "canonical" => "jcs-1",
          "nodes" => %{
            cat_node => %{
              "limits" => limits_map(),
              "edges" => %{
                "@ingress" => %{
                  "egress" => %{
                    "domains" => ["api.example.com"],
                    "methods" => ["GET"],
                    "schemes" => ["https"]
                  }
                }
              }
            }
          }
        })

      profile = profile_summary(%{id: "prof-cat", source_ref: cat_node})

      consent = %{
        id: "consent-cat",
        revision: 1,
        scope: :versionless,
        pinned_version: "",
        invoke_mode: :open_inert,
        shape_digest: "sha256:shape-cat",
        commit_digest: "sha256:commit-cat",
        resolved_policy: blob,
        activation: %{cat_node => cat.release_digest},
        vault_refs: []
      }

      seed(ctx, profile, consent)

      # Authority-less refusal first: without a consent-rooted authority
      # nothing executes, so the blob below is provably the only policy in
      # play.
      assert {:error, no_authority_error} =
               Opus.Dispatch.run(ctx, "#{cat_node}:0.1.0", @run)

      assert no_authority_error =~ "without an authority is not a thing"

      execution_id = "exec_chain_cat_#{System.unique_integer([:positive])}"

      _result =
        Opus.run_root(ctx, :default, "#{cat_node}:0.1.0", @run, execution_id: execution_id)

      assert entered!(execution_id).profile_id == "prof-cat"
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

    test "with a charge identity the hold is a row, taken before the run and given back after", %{
      ctx: ctx
    } do
      auth = authority_with_edges(%{@target_node => %{}})

      {:ok, %{attempt: root_attempt}} =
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

      charge = %{
        id: "call:t:1:c1:g0",
        attempt: root_attempt.attempt,
        generation: 0,
        holder_execution_id: nil
      }

      _result =
        Opus.run_child(
          auth,
          "#{@target_node}:0.1.0",
          nil,
          @run,
          child_opts(ctx, charge: charge)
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
          %{charge | id: "other"},
          1
        )

      assert {:error, {:invoke_denied, :invoke_budget_exhausted}} =
               Opus.run_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx, charge: charge)
               )

      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end

    test "a hold past its admission window refuses the child before it runs", %{ctx: ctx} do
      import Ecto.Query, only: [from: 2]

      auth = authority_with_edges(%{@target_node => %{}})

      {:ok, %{attempt: root_attempt}} =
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

      charge = %{
        id: "call:t:1:c2:g0",
        attempt: root_attempt.attempt,
        generation: 0,
        holder_execution_id: child_id
      }

      :ok = Arca.BudgetReservations.charge(Sanctum.Context.actor(ctx), auth.budget.id, charge, 1)
      past = DateTime.add(DateTime.utc_now(), -1, :second)

      {1, _} =
        from(c in Arca.Schemas.BudgetCharge,
          where: c.athanor_id == ^ctx.athanor_id and c.id == ^charge.id
        )
        |> Arca.Repo.update_all(set: [admit_by: past])

      assert {:error, _} =
               Opus.run_child(
                 auth,
                 "#{@target_node}:0.1.0",
                 nil,
                 @run,
                 child_opts(ctx, charge: charge, execution_id: child_id)
               )

      assert Arca.Repo.get(Arca.Schemas.Execution, child_id) == nil
      assert Sanctum.TestContext.invoke_budget(auth).in_flight == 0
    end
  end
end
