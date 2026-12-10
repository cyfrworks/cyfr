# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.RetainedInputTest do
  @moduledoc """
  A turn's model call's `retained_input` rides the real path — `Opus`,
  admission, the worker service's runner, the record — to the payload
  store: the brain's reagent receives the call as sent, the store keeps
  the retained call, and the row's hash describes what was sent.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Consent.{Bootstrap}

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
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @brain in minted
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx}
  end

  test "the store keeps the retained form of a turn's model call's input", %{ctx: ctx} do
    # A turn's model call is a root on the brain's own grant, the key
    # bound on the brain's own profile.
    Sanctum.Test.ConsentFixtures.bind_key!(ctx, @brain, %{"OPENAI_API_KEY" => "sk-test-openai"})
    {:ok, authority} = Opus.authority_for(ctx, :default, @brain)
    id = Prima.UUID7.execution_id()

    sent = %{"function" => @describe, "args" => %{"model" => "SENT-ONLY"}}
    kept = %{"function" => @describe, "args" => %{}}

    assert {:ok, _} =
             Opus.run_root(ctx, {:id, authority.profile_id}, @brain, sent,
               consent_id: authority.consent_id,
               turn_id: "turn_retained",
               execution_id: id,
               read_threads: [],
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
