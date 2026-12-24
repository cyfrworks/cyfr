# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.ModelsListingTest do
  @moduledoc """
  The console's listing runs a brain as Aqua only when the host would
  decide every line of that run allowed at once
  (`Sanctum.Questions.allows/4`), so it opens no card. A run that names
  no entry, with two entries allowed always for Aqua on its key's line,
  is asked which: the listing runs nothing then, and runs the brain once
  one allowed entry is left.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.{QuestionFixtures, ScriptedWorker, SeedBundle}

  @seed_root Path.expand("../../../../seed", __DIR__)
  @line "credential api_key api.openai.com"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path =
      Path.join(System.tmp_dir!(), "models_listing_#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(test_path) end)
    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, test_path})
    Prima.Test.Env.put_app_env(:arca, :seed_path, @seed_root)

    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
    {:ok, ctx: ctx}
  end

  test "two entries allowed always for Aqua: the host asks which, so the listing runs " <>
         "nothing and opens no card; with one left it runs the brain",
       %{ctx: ctx} do
    unit = install!(ctx)
    first = always!(ctx, key!(ctx, "openai-key", "sk-test-one"))
    _second = always!(ctx, key!(ctx, "openai-key-2", "sk-test-two"))

    start_supervised!({ScriptedWorker, ref: "r:local.openai", script: []})

    assert {:ok, catalogue} = Aqua.models(ctx)
    assert catalogue["models"] == %{}
    assert catalogue["errors"] == %{}
    assert executions(ctx) == []
    assert {:ok, []} = Sanctum.Questions.pending(ctx)

    # The host's own decision for a run of the brain as Aqua, naming no
    # entry, on the same line: a card.
    {:ok, row} = Sanctum.Consent.Entries.get_entry(ctx, "openai", unit.version, "local", "r")

    run =
      QuestionFixtures.run!(
        ctx,
        %{name: "openai", version: unit.version, release_digest: row.release_digest},
        caller: "agent:aqua"
      )

    request =
      QuestionFixtures.request(%{
        line: {:credential, {"api_key", "api.openai.com"}},
        summary: "call api.openai.com",
        operation: "GET https://api.openai.com/v1/models"
      })

    assert {:pending, _ref} =
             Sanctum.Questions.ask(%{ctx | origin: :interactive}, run, 1, request)

    # One allowed entry left: the host uses it, and the listing runs.
    :ok = Sanctum.Questions.forget(ctx, first.id)
    listed = length(executions(ctx))

    assert {:ok, %{"models" => %{"openai" => []}}} = Aqua.models(ctx)
    assert length(executions(ctx)) == listed + 1
  end

  # The Aqua page's List its models: the catalogue runs nothing for a key
  # no answer covers, and the person's press runs the brain once as Aqua,
  # in their own watched context, so its line asks them on their card.
  test "on the person's demand one brain is run as Aqua with no answer standing, where the " <>
         "catalogue runs none",
       %{ctx: ctx} do
    install!(ctx)
    key!(ctx, "openai-key", "sk-test-one")
    start_supervised!({ScriptedWorker, ref: "r:local.openai", script: []})

    assert {:ok, %{"models" => models, "refs" => %{"openai" => "r:local.openai"}}} =
             Aqua.models(ctx)

    assert models == %{}
    assert executions(ctx) == []

    assert {:ok, []} = Aqua.models(%{ctx | origin: :interactive}, "r:local.openai")
    assert [run] = executions(ctx)
    assert {run.caller, run.origin} == {"agent:aqua", "interactive"}
    assert run.reference =~ "r:local.openai"

    # A caller that may not read the athanor's entries runs nothing.
    assert {:error, _sentence} = Aqua.models(%{ctx | authenticated: false}, "r:local.openai")
    assert length(executions(ctx)) == 1
  end

  # A refused key is asked again by its person's press and never by a page
  # opening, until another is in its place or a call with it is taken.
  test "a key its provider refused is run by no listing until its value is replaced or a call " <>
         "with it is taken, and a list of models takes no chat's refusal back",
       %{ctx: ctx} do
    install!(ctx)
    entry = key!(ctx, "openai-key", "sk-test-one")
    always!(ctx, entry)
    start_supervised!({ScriptedWorker, ref: "r:local.openai", script: []})
    ref = "r:local.openai"
    declined = {:declined, %{"kind" => "authentication", "message" => "invalid x-api-key"}}
    said = fn -> ctx |> Aqua.providers() |> elem(1) |> Enum.find(&(&1.ref == ref)) end
    asked = fn -> Aqua.Models.asked_with(ctx, ref) end
    heard = &Aqua.Models.heard(ctx, ref, &1, asked.(), &2)

    listed? = fn ->
      before = length(executions(ctx))
      assert {:ok, %{"refs" => %{"openai" => ^ref}}} = Aqua.models(ctx)
      length(executions(ctx)) > before
    end

    assert said.().refused == nil
    assert listed?.()

    # Refused in a chat.
    :ok = heard.(:chat, declined)
    assert %{state: :ready, refused: "invalid x-api-key"} = said.()
    refute listed?.()

    # The person's press asks, and its list is no proof of the key.
    assert {:ok, []} = Aqua.models(ctx, ref)
    assert said.().refused == "invalid x-api-key"
    :ok = heard.(:chat, {:ok, %{"content" => []}})
    assert said.().refused == nil

    # Refused by a listing too, it stays the chat's: no list takes it back.
    :ok = heard.(:chat, declined)
    :ok = heard.(:models, declined)
    assert {:ok, []} = Aqua.models(ctx, ref)
    assert said.().refused == "invalid x-api-key"
    :ok = heard.(:chat, {:ok, %{"content" => []}})

    # Refused by the listing itself, which the press then takes back.
    :ok = heard.(:models, declined)
    refute listed?.()
    assert {:ok, []} = Aqua.models(ctx, ref)
    assert said.().refused == nil

    # Another value in its place.
    :ok = heard.(:chat, declined)
    with_the_first = asked.()

    {:ok, _rev} =
      Sanctum.TestContext.rotate_vault(ctx, %{
        id: entry.id,
        fields: %{"OPENAI_API_KEY" => "sk-test-two"},
        expected_payload_rev: 0
      })

    assert said.().refused == nil
    assert listed?.()

    # A refusal of the value before it, come late, says nothing of this one.
    late = fn -> Aqua.Models.heard(ctx, ref, :chat, with_the_first, declined) end
    :ok = late.()
    assert said.().refused == nil
    :ok = heard.(:chat, declined)
    :ok = late.()
    assert said.().refused == "invalid x-api-key"
    :ok = heard.(:chat, {:ok, %{"content" => []}})

    # A call that began before the key was refused takes nothing back.
    early = asked.()
    :ok = heard.(:chat, declined)
    :ok = Aqua.Models.heard(ctx, ref, :chat, early, {:ok, %{"content" => []}})
    assert said.().refused == "invalid x-api-key"
    :ok = heard.(:chat, {:ok, %{"content" => []}})

    # Any other decline says nothing of the key.
    limited = {:declined, %{"kind" => "rate-limited", "message" => "slow down"}}
    :ok = heard.(:chat, limited)
    assert said.().refused == nil
  end

  defp always!(ctx, entry) do
    {:ok, standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "openai",
        @line,
        Prima.Question.Line.digest(@line),
        %Prima.Question.Standing{effect: :allow, caller: {:agent, Prima.AgentRef.soul_name()}},
        %{vault_entry_id: entry.id}
      )

    standing
  end

  defp key!(ctx, name, secret) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: name,
        kind: "api_key",
        fields: %{"OPENAI_API_KEY" => secret},
        destination: %{"hosts" => ["api.openai.com"]}
      })

    entry
  end

  # The openai brain as the seed ships it, installed by hand, the athanor
  # marked filled so a listing starts no fill of its own behind the test.
  defp install!(ctx) do
    unit = SeedBundle.local_unit!(@seed_root, "r", "openai")
    segments = Compendium.EntryPath.version_dir("r", "local", unit.name, unit.version)
    :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), segments)
    {:ok, _} = Compendium.Registry.register_from_arca(ctx, segments)
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    unit
  end

  defp executions(ctx), do: Arca.Execution.list(Sanctum.Context.actor(ctx), status: :all)
end
