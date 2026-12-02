# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetainedInputTest do
  @moduledoc """
  A child run's `retained_input` rides the real path — `Opus`,
  admission, the worker service's runner, the record — to the payload
  store: the brain's reagent receives the call as sent, the store keeps
  the retained call, and the row's hash describes what was sent.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Consent.{Bootstrap}

  @soul "agent:local.aqua"
  @brain "r:local.openai"
  @describe "model:chat/chat@1.0.0#describe"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "retained_#{System.unique_integer([:positive])}")
    keys = [:test_storage]
    prev = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {key, value} <- prev do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    Cyfr.Test.SeedBundle.lay!(~w(openai files http))

    ctx = Sanctum.TestContext.local(:prism)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @soul in minted
    {:ok, ctx: ctx}
  end

  test "the store keeps the retained form of a child run's input", %{ctx: ctx} do
    # The soul's edge selects the key bound on the brain's own profile; a
    # child run needs one bound, even for a `describe` that reads no key.
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @brain, %{"OPENAI_API_KEY" => "sk-test-openai"})
    {:ok, authority} = Opus.authority_for(ctx, :default, @soul)
    id = Prima.UUID7.execution_id()

    sent = %{"function" => @describe, "args" => %{"model" => "SENT-ONLY"}}
    kept = %{"function" => @describe, "args" => %{}}

    assert {:ok, _} =
             Opus.run_child(authority, @brain, nil, sent,
               ctx: Sanctum.Context.enter_guest(ctx),
               execution_id: id,
               parent_execution_id: Cyfr.Test.AttemptFixtures.lineage!(ctx).parent_execution_id,
               root_execution_id: "exec_root_#{System.unique_integer([:positive])}",
               retained_input: kept
             )

    assert {:ok, _payload, bytes} =
             Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "input")

    refute bytes =~ "SENT-ONLY"
    assert Jason.decode!(bytes) == kept

    row = Arca.Repo.get!(Arca.Schemas.Execution, id)
    assert row.input_hash == Arca.Execution.hash_input(sent)
  end
end
