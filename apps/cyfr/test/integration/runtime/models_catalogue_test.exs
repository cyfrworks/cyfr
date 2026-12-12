# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.ModelsCatalogueTest do
  @moduledoc """
  The console's model listing is a fan-out over Aqua's brains, the fixed
  list `r:local.openai` and `r:local.openrouter`, run as Aqua: every
  installed brain is named under `refs` by its name, and one is run only
  once the person's standing answers cover its key's line for Aqua, so a
  listing opens no card and waits on nobody, and an installed reagent
  that is not a brain is not asked at all. Opening Aqua's panel with a
  key entered and nothing answered leaves no run, no question and
  nothing waiting on the person; once the person answered a turn's card
  always, the listing runs the brain as Aqua and its answer is the
  brain's row.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.{ScriptedWorker, SeedBundle}

  @seed_root Path.expand("../../../../../seed", __DIR__)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "models_cat_#{System.unique_integer([:positive])}")
    keys = [:test_storage, :seed_path]
    prev = Map.new(keys, &{&1, Application.get_env(:arca, &1)})
    Application.put_env(:arca, :test_storage, {:local, test_path})
    Application.put_env(:arca, :seed_path, @seed_root)

    on_exit(fn ->
      File.rm_rf!(test_path)

      for {key, value} <- prev do
        if value,
          do: Application.put_env(:arca, key, value),
          else: Application.delete_env(:arca, key)
      end
    end)

    # The person whose cards a listing's lines would be.
    {ctx, _user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
    {:ok, ctx: ctx}
  end

  test "every installed brain is listed; none no answer covers is run or an error", %{
    ctx: ctx
  } do
    models = install!(ctx)

    assert {:ok, catalogue} = Aqua.models(ctx)

    expected_refs = Map.new(models, &{&1.name, &1.ref})
    assert catalogue["refs"] == expected_refs

    # No standing answer covers a brain's line: no brain is run, and none
    # is an error, only not asked yet.
    assert executions(ctx) == []
    assert catalogue["models"] == %{}
    assert catalogue["errors"] == %{}

    refute Map.has_key?(catalogue["refs"], "files")

    # The console's reading of it: nothing to pick from, nothing dropped.
    assert %{models: %{}, refs: refs} = PrismWeb.ModelCatalog.parse(catalogue)
    assert refs == catalogue["refs"]
  end

  # The panel loads the catalogue on every pane mount: with a key entered
  # and no line of it answered, an opening runs nothing, opens no card and
  # leaves nothing waiting on the person.
  test "opening the panel with a key and no standing answer opens no card and starts no run",
       %{ctx: ctx} do
    install!(ctx)
    key!(ctx)

    :ok = PrismWeb.ModelCatalog.load(ctx, 1)
    assert_receive {:list_models_result, _tag, 1, {:ok, catalogue}}, 30_000
    assert %{"models" => %{}, "errors" => %{}, "refused" => %{}} = catalogue
    assert catalogue["refs"]["openai"] == "r:local.openai"

    assert executions(ctx) == []
    assert {:ok, []} = Sanctum.Questions.pending(ctx)

    assert {:ok, waiting} = Cyfr.Providers.Attention.waiting(ctx, ctx.user_id)
    assert Enum.filter(waiting, &(to_string(&1.kind) == "failed_run")) == []
  end

  # A turn's card answered always covers the listing too: both are Aqua's
  # calls. The brain is run as Aqua and its models fill the rows; a brain
  # no answer covers is still not run.
  test "after an always given on a turn's card the listing runs as Aqua and fills the rows",
       %{ctx: ctx} do
    install!(ctx)
    entry = key!(ctx)
    line = "credential api_key api.openai.com"

    {:ok, _standing} =
      Sanctum.Questions.set(
        ctx,
        "local",
        "openai",
        line,
        Sanctum.Questions.line_digest(line),
        %Prima.Question.Standing{effect: :allow, caller: {:agent, Prima.AgentRef.soul_name()}},
        %{vault_entry_id: entry.id}
      )

    # The worker plays the brain; its `models` answers a list, empty here
    # (`ScriptedWorker`), which is openai's row: answered, not unasked.
    start_supervised!({ScriptedWorker, ref: "r:local.openai", script: []})

    assert {:ok, catalogue} = Aqua.models(ctx)
    assert catalogue["models"] == %{"openai" => []}
    assert catalogue["errors"] == %{}

    assert [%{reference: reference, caller: "agent:aqua"}] = executions(ctx)
    assert reference =~ "r:local.openai"
    assert {:ok, []} = Sanctum.Questions.pending(ctx)
  end

  # The person's key for openai, entered as the Aqua page enters it.
  defp key!(ctx) do
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "openai-key",
        kind: "api_key",
        fields: %{"OPENAI_API_KEY" => "sk-test"},
        destination: %{"hosts" => ["api.openai.com"]}
      })

    entry
  end

  # Aqua's brains as the seed ships them and its files reagent, which is no
  # brain, installed, with no entry in the vault.
  defp install!(ctx) do
    models =
      for brain <- Aqua.Models.brains() do
        {:ok, %{name: name}} = Prima.EntryRef.parse(brain)
        SeedBundle.local_unit!(@seed_root, "r", name)
      end

    files = SeedBundle.local_unit!(@seed_root, "r", "files")

    for unit <- models ++ [files] do
      segments = Compendium.EntryPath.version_dir("r", "local", unit.name, unit.version)
      :ok = Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), segments)
      {:ok, _} = Compendium.Registry.register_from_arca(ctx, segments)
    end

    # The athanor is filled by hand above; marked so, a listing starts no
    # fill of its own behind this test.
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get(ctx.instance, ctx.athanor_id)
    {:ok, _} = Sanctum.TestContext.mark_provisioned(athanor)
    models
  end

  defp executions(ctx), do: Arca.Execution.list(Sanctum.Context.actor(ctx), status: :all)
end
