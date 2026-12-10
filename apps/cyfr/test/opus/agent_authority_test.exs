# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AgentAuthorityTest do
  @moduledoc """
  A turn's model call is a root of its own on the brain's own manifest,
  naming its turn, with no parent: the authority built for one brain holds
  that brain's graph and destination alone, and binds no key. A crew
  member is no source of its own.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Opus.Admission

  @openai "r:local.openai"
  @turn "turn_agent_authority"
  @openrouter "r:local.openrouter"
  @describe %{"function" => "model:chat/chat@1.0.0#describe", "args" => %{}}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "agent_auth_#{System.unique_integer([:positive])}")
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

    seed = Cyfr.Test.SeedBundle.lay!(~w(openai openrouter files http))

    # A crew member of the seed's own, on a brain the soul does not run on.
    :ok =
      Cyfr.Test.SeedBundle.member!(seed, "explorer",
        brain_ref: @openrouter,
        model: "openai/gpt-5.2"
      )

    ctx = Sanctum.TestContext.local(:prism)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    Sanctum.TestContext.ready!(ctx.athanor_id)
    {:ok, ctx: ctx}
  end

  test "a brain's model call is a root on the brain's own manifest, naming its turn", %{
    ctx: ctx
  } do
    {:ok, %{authority: authority}} = Admission.root(ctx, @openai)
    assert authority.source_ref == @openai
    assert authority.resources.vault == nil

    # The call roots on the brain's own manifest, with no parent, and names
    # its turn: its own answers about itself need no key.
    assert {{:ok, %{output: output}}, id} = turn_call(ctx)
    assert %{"ok" => %{"provider" => "openai"}} = output

    assert %{parent_execution_id: nil, turn_id: @turn, caller: "agent:aqua"} =
             Arca.Repo.get!(Arca.Schemas.Execution, id)

    # A crew member builds no authority of its own.
    assert {:error, _} = Admission.root(ctx, "agent:local.explorer")
  end

  # A brain's damage is the brain's own graph's.
  @tag :capture_log
  test "a model reagent whose stored manifest does not decode is its graph's damage, " <>
         "never a setup to make",
       %{ctx: ctx} do
    {count, _} =
      Ecto.Query.from(c in Arca.Schemas.Entry,
        where: c.athanor_id == ^ctx.athanor_id and c.kind == "r" and c.name == "openai"
      )
      |> Arca.Repo.update_all(set: [manifest: "not json"])

    assert count > 0

    assert {:error, {:corrupt, _damage}} = Admission.root(ctx, @openai)
  end

  # Shared permission is not shared secret material: each brain's model
  # calls run under that brain's own manifest, so a member's call on one
  # brain never reaches another's host.
  test "two brains run each under its own manifest, to its own host", %{ctx: ctx} do
    for {brain, host} <- [{@openai, "api.openai.com"}, {@openrouter, "openrouter.ai"}] do
      {:ok, %{authority: authority}} = Admission.root(ctx, brain)
      assert Map.keys(authority.policy.nodes) == [brain]
      assert authority.resources.vault == nil
      assert authority.resources.egress.domains == [host]
    end
  end

  # A turn's model call as Aqua makes it: a root on the brain's manifest,
  # naming its turn, seeded with the turn's read threads. Answers the run's
  # answer and its id.
  defp turn_call(ctx) do
    id = Prima.UUID7.execution_id()

    answer =
      Opus.run_root(ctx, @openai, @describe,
        turn_id: @turn,
        execution_id: id,
        read_threads: [],
        retention_class: "chat_step"
      )

    {answer, id}
  end
end
