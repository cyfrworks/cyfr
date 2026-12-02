# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

Code.require_file("support/nested_execution_helper.exs", __DIR__)

defmodule Cyfr.AuthorityExecutionTest do
  # Execute a real probe under bootstrap consent loaded from the database.
  # What each run's guest entered with is the authority its runner was
  # handed, at its attach or at its admission, read on the suite's wire.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.TwoServices
  alias Cyfr.Test.NestedExecution, as: Probe
  alias Sanctum.Consent.Bootstrap

  @moduletag timeout: 120_000

  @probe_node "r:local.nested-probe"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    TwoServices.watch!()

    test_path = Path.join(System.tmp_dir!(), "authority_char_#{:rand.uniform(1_000_000)}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # The production source, not the Memory fixture: bootstrap writes real
    # rows and the loader reads them back.

    ctx = Sanctum.TestContext.local(:api)
    :ok = Probe.publish_probe!(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    Sanctum.TestContext.ready!(ctx.athanor_id)

    assert @probe_node in minted

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    {:ok, ctx: ctx}
  end

  test "a pinned profile id from another athanor is not found, not rooted", %{ctx: ctx} do
    {:ok, %{profile_id: profile_id}} =
      Opus.authority_for(ctx, :default, @probe_node)

    # The one place an agent-authored string selects an authority is a
    # launch's `execution.run`/`run_stream` arm (`Aqua.Launch`), which forwards
    # args["profile"] verbatim. The containment is that candidates load
    # for the CALLER's focused athanor — so a profile id minted elsewhere
    # answers not-found instead of rooting a foreign authority.
    elsewhere = %{ctx | athanor_id: "ath_b"}

    assert {:error, {:not_found, ^profile_id}} =
             Opus.authority_for(elsewhere, {:id, profile_id}, @probe_node)

    # At home the same id resolves: the refusal above is scoping, not the
    # id's form.
    assert {:ok, %{profile_id: ^profile_id}} =
             Opus.authority_for(ctx, {:id, profile_id}, @probe_node)
  end

  test "a self-invoking chain keeps the consented authority at every level", %{ctx: ctx} do
    # The probe runs itself, which runs itself again: two levels below the
    # root.
    nested = Probe.steps([%{"call" => Probe.run(Probe.echo())}])
    chain = Probe.steps([%{"call" => Probe.run(nested)}])
    {:ok, run_result} = Opus.run_root(ctx, :default, Probe.probe_ref(), chain, [])

    assert run_result.status == :completed

    root_id = run_result.metadata.execution_id

    run =
      Arca.Repo.all(
        from(e in Arca.Schemas.Execution, where: e.root_execution_id == ^root_id, select: e.id)
      )

    # Root plus two self-invoked descendants, all bound to the same node
    # under the same profile — a reagent is not a boundary against
    # itself, and every level runs under the consented authority, none on
    # ambient permissions.
    authorities = Enum.map(run, &TwoServices.entered/1)
    assert length(authorities) == 3
    assert Enum.all?(authorities, &(&1.cursor == {:bound, @probe_node}))
    assert authorities |> Enum.map(& &1.depth) |> Enum.sort() == [0, 1, 2]

    for authority <- authorities do
      assert authority.profile_id
      assert authority.resources != :none
    end

    # Every descendant row carries the root's activation digest; only the
    # root row carries the graph.
    root_row = Arca.Repo.get(Arca.Schemas.Execution, run_result.metadata.execution_id)
    assert root_row.activation_digest
    assert root_row.activation_graph

    children =
      Arca.Repo.all(
        from(e in Arca.Schemas.Execution,
          where: e.parent_execution_id == ^run_result.metadata.execution_id
        )
      )

    assert children != []

    for child <- children do
      assert child.activation_digest == root_row.activation_digest
      assert child.activation_graph == nil
    end
  end

  test "guest emits are attributed: origin and emitting node in the envelope", %{ctx: ctx} do
    {:ok, run_result} =
      Opus.run_root(
        ctx,
        :default,
        Probe.probe_ref(),
        Probe.steps([%{"emit" => Jason.encode!(%{"note" => "one"})}]),
        []
      )

    assert run_result.status == :completed

    events =
      Opus.Events.since(ctx.instance, run_result.metadata.execution_id, {0, 0}, ctx.athanor_id)

    emit = Enum.find(events, &(&1.type == "emit"))

    assert emit != nil
    # The envelope names its origin and emitting node, so a consumer can
    # always tell a guest-authored event from the host's.
    assert emit.origin == "guest"
    assert emit.node == @probe_node

    terminal = Enum.find(events, &(&1.type != "emit"))
    assert terminal == nil or terminal.origin == "host"
  end

  test "an in-chain control-plane tool call passes the full conjunction", %{ctx: ctx} do
    # entry.search is in the probe's expanded ingress tools (bootstrap
    # expanded the manifest allowlist), the action is in-chain-annotated,
    # and the caller identity holds the permission — all three legs.
    {:ok, run_result} =
      Opus.run_root(
        ctx,
        :default,
        Probe.probe_ref(),
        Probe.steps([%{"call" => Probe.search()}]),
        []
      )

    assert run_result.status == :completed

    # The search answered, and its result reached the guest as its JSON text.
    assert [%{"ok" => answer}] = run_result.output
    assert %{"entries" => _} = Jason.decode!(answer)
  end

  test "an in-chain tool outside the consent's edge is denied", %{ctx: ctx} do
    # webhook.list is in-chain-annotated but outside the probe's expanded
    # tools, so the chain authority's transition relation refuses the
    # dispatch — this is the only layer, and its verdict reaches the guest
    # as CYFR's refusal naming the authority denial.
    {:ok, run_result} =
      Opus.run_root(
        ctx,
        :default,
        Probe.probe_ref(),
        Probe.steps([%{"call" => Probe.tool("webhook", "list")}]),
        []
      )

    assert run_result.status == :completed

    assert [%{"err" => %{"refused" => %{"kind" => "dispatch_error", "message" => message}}}] =
             run_result.output

    assert message =~ "Denied by chain authority"
  end
end
