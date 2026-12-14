# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ChainScopeTest do
  # Cancel, logs and list are chain-scoped for in-chain callers: a running
  # reagent reaches its own subtree, never a sibling's execution or the
  # operator's. External-plane callers keep the tenant-wide view — members
  # of an athanor are interchangeable there by design.
  use ExUnit.Case, async: false

  alias Opus.Record

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  # A child is admitted under its parent's attempt and the stamp that
  # attempt stores, as admission names them (`Opus.Record.inherited_grant/3`).
  # `opts[:authority]` is the authority a root's chain calls under: the
  # root holds its budget's reservation, as every root does.
  defp record!(ctx, opts \\ []) do
    {authority, opts} = Keyword.pop(opts, :authority)
    call = %{"function" => "api#run", "args" => %{}}
    record = Record.new(ctx, "r:local.scoped:1.0.0", call, [function: "api#run"] ++ opts)

    {:ok, record} =
      Record.write_started(ctx, record, inherited(ctx, record) ++ reservation(authority))

    record
  end

  defp reservation(nil), do: []

  defp reservation(%Prima.Authority{budget: budget}),
    do: [reservation: %{budget_id: budget.id, cap: budget.cap}]

  defp inherited(_ctx, %Record{parent_execution_id: nil}), do: []

  defp inherited(ctx, %Record{parent_execution_id: parent}) do
    {:ok, grant} = Record.inherited_grant(ctx.instance, ctx.athanor_id, parent)
    attempt = Arca.Repo.get!(Arca.Schemas.Execution, parent).current_attempt
    [parent_attempt: attempt, grant: grant]
  end

  describe "root_execution_id stamping" do
    test "a root stamps itself; a child carries the root", %{ctx: ctx} do
      root = record!(ctx)
      assert root.root_execution_id == root.id

      child = record!(ctx, parent_execution_id: root.id)
      grandchild = record!(ctx, parent_execution_id: child.id)

      assert {child.root_execution_id, grandchild.root_execution_id} == {root.id, root.id}
      refute child.id == root.id

      {:ok, reloaded} = Record.get(ctx, child.id)
      assert reloaded.root_execution_id == root.id
    end
  end

  describe "in-chain scope" do
    setup %{ctx: ctx} do
      root = record!(ctx)
      child = record!(ctx, parent_execution_id: root.id)
      stranger = record!(ctx)

      {:ok, root: root, child: child, stranger: stranger}
    end

    test "logs reach own-chain rows and refuse strangers",
         %{ctx: ctx, root: root, child: child, stranger: stranger} do
      lineage = %{"root_execution_id" => root.id}

      assert {:ok, %{execution_id: id}} =
               Opus.Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(%{"action" => "logs", "execution_id" => child.id}, lineage)
               )

      assert id == child.id

      # The root itself is in its own chain.
      assert {:ok, _} =
               Opus.Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(%{"action" => "logs", "execution_id" => root.id}, lineage)
               )

      assert {:error, message} =
               Opus.Provider.handle(
                 "execution",
                 ctx,
                 Map.merge(%{"action" => "logs", "execution_id" => stranger.id}, lineage)
               )

      assert message =~ "not found in this chain"
    end

    test "cancel refuses a stranger's execution", %{ctx: ctx, root: root, stranger: stranger} do
      assert {:error, message} =
               Opus.Provider.handle("execution", ctx, %{
                 "action" => "cancel",
                 "execution_id" => stranger.id,
                 "root_execution_id" => root.id
               })

      assert message =~ "not found in this chain"

      {:ok, untouched} = Record.get(ctx, stranger.id)
      assert untouched.status == :running
    end

    test "list is filtered to the caller's subtree",
         %{ctx: ctx, root: root, child: child, stranger: stranger} do
      {:ok, %{executions: scoped}} =
        Opus.Provider.handle("execution", ctx, %{
          "action" => "list",
          "root_execution_id" => root.id
        })

      ids = Enum.map(scoped, & &1.execution_id)
      assert root.id in ids
      assert child.id in ids
      refute stranger.id in ids
    end
  end

  describe "external plane" do
    test "without host-injected lineage the tenant-wide view is unchanged", %{ctx: ctx} do
      root = record!(ctx)
      stranger = record!(ctx)

      assert {:ok, _} =
               Opus.Provider.handle("execution", ctx, %{
                 "action" => "logs",
                 "execution_id" => stranger.id
               })

      {:ok, %{executions: all}} =
        Opus.Provider.handle("execution", ctx, %{"action" => "list"})

      ids = Enum.map(all, & &1.execution_id)
      assert root.id in ids
      assert stranger.id in ids
    end
  end

  describe "lineage cannot be forged" do
    test "a guest-supplied root_execution_id is dropped before dispatch", %{ctx: ctx} do
      authority = authority()
      root = record!(ctx, authority: authority)
      stranger = record!(ctx)

      # The guest claims the stranger's chain; the host says otherwise.
      # call_in_chain drops the guest's key and re-injects only the
      # lineage it was told, so the stranger stays out of reach.
      {:error, message} =
        Sanctum.Gate.call_in_chain(
          "execution",
          ctx,
          %{
            "action" => "logs",
            "execution_id" => stranger.id,
            "root_execution_id" => stranger.id
          },
          authority,
          lineage: %{
            parent_execution_id: root.id,
            root_execution_id: root.id,
            attempt: root.attempt
          }
        )

      assert message =~ "not found in this chain"
    end

    # The root a chain's call is scoped to is the calling execution's own,
    # as its row holds it (`Sanctum.Dispatch`): a lineage that names
    # another root's leaves that root's runs out of reach.
    test "a lineage naming another root is read under the calling execution's own", %{ctx: ctx} do
      authority = authority()
      root = record!(ctx, authority: authority)
      stranger = record!(ctx)

      {:error, message} =
        Sanctum.Gate.call_in_chain(
          "execution",
          ctx,
          %{"action" => "logs", "execution_id" => stranger.id},
          authority,
          lineage: %{
            parent_execution_id: root.id,
            root_execution_id: stranger.id,
            attempt: root.attempt
          }
        )

      assert message =~ "not found in this chain"
    end

    test "a guest-planed context cannot read execution records at all", %{ctx: ctx} do
      authority = authority()
      stranger = record!(ctx, authority: authority)

      # Belt to the chain scope's braces: reading a record needs
      # `storage_read`, which the guest plane may not use, so the read is
      # refused before any row or lineage question arises.
      {:error, message} =
        Sanctum.Gate.call_in_chain(
          "execution",
          Sanctum.Context.enter_guest(ctx),
          %{"action" => "logs", "execution_id" => stranger.id},
          authority,
          lineage: %{
            parent_execution_id: stranger.id,
            root_execution_id: stranger.id,
            attempt: stranger.attempt
          }
        )

      assert message == {:guest_plane, :storage_read}
    end
  end

  defp authority do
    node = "r:local.scoper"

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
            "max_concurrent_tasks" => 10
          },
          "edges" => %{"@ingress" => %{"tools" => ["execution.logs"]}}
        }
      }
    }

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, auth} =
      Prima.Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:scope"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    auth
  end

  describe "guest plane cannot re-root execution" do
    setup %{ctx: ctx} do
      {:ok, guest: Sanctum.Context.enter_guest(ctx)}
    end

    for action <- ["run", "run_stream"] do
      test "execution.#{action} is refused for a guest-planed context", %{guest: guest} do
        assert {:error, message} =
                 Opus.Provider.handle(
                   "execution",
                   guest,
                   %{"action" => unquote(action), "reference" => "r:local.x:1.0.0"}
                 )

        assert message =~ "cannot be invoked in-chain"
      end
    end

    test "guest-plane read actions answer their own refusal", %{guest: guest} do
      # The guard is scoped to the two authority-rooting actions; a read is
      # refused by the permission reading a record needs, not by it.
      assert Opus.Provider.handle(
               "execution",
               guest,
               %{"action" => "logs", "execution_id" => "exec_missing"}
             ) == {:error, {:guest_plane, :storage_read}}
    end
  end
end
