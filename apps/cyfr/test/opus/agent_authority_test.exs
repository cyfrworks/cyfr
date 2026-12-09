# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.AgentAuthorityTest do
  @moduledoc """
  A turn's model call is a root of its own on the brain's own grant, the
  profile the turn pinned for its brain, naming its turn, with no parent:
  a call on one brain carries that brain's key, destination and limits
  alone. A crew member is no source of its own.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Opus.Admission
  alias Sanctum.Consent.{Bootstrap}

  @soul "agent:local.aqua"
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

  test "a brain's model call is a root on the brain's own grant, the key bound on its own " <>
         "profile, naming its turn",
       %{ctx: ctx} do
    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert @openai in minted

    # Until the person binds a key the brain's grant holds none: its own
    # answers about itself, which need none, run under it with nothing
    # attached.
    {:ok, unbound} = Admission.authority_for(ctx, :default, @openai)
    assert unbound.source_ref == @openai
    assert unbound.resources.vault == nil

    assert {{:ok, %{output: _}}, _id} = turn_call(ctx, unbound)

    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "openai key",
        kind: "api_key",
        # The provider openai's need names.
        provider_hint: "openai.com",
        fields: %{"OPENAI_API_KEY" => "sk-test-openai"},
        # The run reads the key itself, so the entry is disclosed.
        destination: %{"hosts" => ["api.openai.com"]},
        disclose: true
      })

    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: @openai})

    decisions = %{
      ref: @openai,
      bindings: [%{need: "api_key", entry_id: entry.id}]
    }

    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    {:ok, authority} = Admission.authority_for(ctx, :default, @openai)
    assert Sanctum.Consent.Loader.pinned_intact?(ctx, authority)
    assert authority.resources.vault.entry_id == entry.id

    # A root pin whose profile row is missing is not intact: the loader
    # fails closed rather than trusting a constructed authority.
    refute Sanctum.Consent.Loader.pinned_intact?(ctx, %{authority | profile_id: "prof_missing"})

    # The call roots on the brain's pinned grant whole, its key among it,
    # with no parent, and names its turn.
    assert {{:ok, %{output: output}}, id} = turn_call(ctx, authority)
    assert %{"ok" => %{"provider" => "openai"}} = output

    assert %{parent_execution_id: nil, turn_id: @turn, profile_id: profile_id, caller: caller} =
             Arca.Repo.get!(Arca.Schemas.Execution, id)

    assert {profile_id, caller} == {authority.profile_id, "agent:aqua"}

    {:ok, [openai]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), @openai)

    :ok = Arca.ProfileStorage.revoke_by_person(Sanctum.Context.actor(ctx), openai.id)
    refute Sanctum.Consent.Loader.pinned_intact?(ctx, authority)

    # A revoked grant roots nothing, and nobody is asked.
    assert {{:error, _refused}, refused_id} = turn_call(ctx, authority)
    refute Arca.Repo.get(Arca.Schemas.Execution, refused_id)

    # A crew member loads no authority of its own.
    assert {:error, _} = Admission.authority_for(ctx, :default, "agent:local.explorer")
  end

  test "the soul's inspection names it by its versionless ref", %{ctx: ctx} do
    {:ok, _} = Bootstrap.run(ctx)

    assert {:ok, @soul, %{"entry_ref" => @soul}} = Admission.inspect_entry(ctx, @soul)
  end

  # A brain's damage meets the brain's own grant.
  @tag :capture_log
  test "a model reagent whose stored manifest does not decode is its own grant's damage, " <>
         "never a setup to make",
       %{ctx: ctx} do
    {:ok, _} = Bootstrap.run(ctx)
    assert {:ok, _} = Admission.authority_for(ctx, :default, @openai)

    {count, _} =
      Ecto.Query.from(c in Arca.Schemas.Entry,
        where: c.athanor_id == ^ctx.athanor_id and c.kind == "r" and c.name == "openai"
      )
      |> Arca.Repo.update_all(set: [manifest: "not json"])

    assert count > 0

    assert {:error, {:corrupt, _damage}} = Admission.authority_for(ctx, :default, @openai)
  end

  # Shared permission is not shared secret material: each brain's model
  # calls run under that brain's own grant, so a member's call on one
  # brain never carries another's key or reaches another's host.
  test "two brains run each under its own grant, with its own key, to its own host", %{
    ctx: ctx
  } do
    {:ok, _} = Bootstrap.run(ctx)
    openai = bind_openai!(ctx, name: "openai key", fields: %{"OPENAI_API_KEY" => "sk-openai"})

    openrouter =
      Sanctum.Test.ConsentFixtures.bind_key!(ctx, @openrouter, %{
        "OPENROUTER_API_KEY" => "or-openrouter"
      })

    for {brain, entry, host} <- [
          {@openai, openai, "api.openai.com"},
          {@openrouter, openrouter, "openrouter.ai"}
        ] do
      {:ok, authority} = Admission.authority_for(ctx, :default, brain)
      assert Map.keys(authority.policy.nodes) == [brain]
      assert authority.resources.vault.entry_id == entry.id
      assert authority.resources.egress.domains == [host]
    end

    # A pinned profile names one brain's grant alone: openai's id never
    # loads for openrouter, so a turn's pin cannot carry a call to another
    # brain's grant.
    {:ok, openai_grant} = Admission.authority_for(ctx, :default, @openai)

    assert {:error, {:not_found, _id}} =
             Admission.authority_for(ctx, {:id, openai_grant.profile_id}, @openrouter)
  end

  # A turn's model call as Aqua makes it: a root on the brain's pinned
  # grant, its context stamped as a launch's is (the run's id, the turn's
  # read threads and Aqua's name), naming its turn. Answers the run's
  # answer and its id.
  defp turn_call(ctx, authority) do
    id = Prima.UUID7.execution_id()

    stamped =
      Sanctum.Context.stamp_launch(ctx, %{read_threads: [], execution_id: id, agent: "aqua"})

    answer =
      Opus.run_root(stamped, {:id, authority.profile_id}, @openai, @describe,
        consent_id: authority.consent_id,
        turn_id: @turn,
        retention_class: "chat_step"
      )

    {answer, id}
  end

  defp bind_openai!(ctx, opts) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: Keyword.fetch!(opts, :name),
        kind: "api_key",
        # The provider openai's need names.
        provider_hint: "openai.com",
        fields: Keyword.get(opts, :fields, %{"OPENAI_API_KEY" => "sk-test-openai"}),
        # The run reads the key itself, so the entry is disclosed.
        destination: %{"hosts" => ["api.openai.com"]},
        disclose: true
      })

    label = Keyword.get(opts, :label, "default")
    {:ok, plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: @openai, label: label})

    decisions = %{
      ref: @openai,
      label: label,
      bindings: [%{need: "api_key", entry_id: entry.id}]
    }

    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    entry
  end
end
