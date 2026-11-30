# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BootstrapFirstRunTest do
  @moduledoc """
  The fresh-install acceptance arc over the REAL tracked bundle: the
  shipped reagents register from the repo tree, bootstrap mints their
  consents from the caps blocks, and a needs-declaring reagent reads
  not-ready until a vault entry is bound through the walk.

  Aqua's brains, the shipped model reagents `r:local.openai` and
  `r:local.openrouter`, come from the seed tree, and a brain's need reads
  not-ready until a key is bound through the walk: CYFR attaches a
  shipped brain's key, so an attach-only entry meets it, while a need the
  reagent reads itself takes a disclosed one. The full first run over the
  bundle is `Sanctum.Provisioning`'s closure test.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.SeedBundle
  alias Sanctum.Consent.Bootstrap
  alias Sanctum.Consent.Loader

  @seed_root Path.expand("../../../../../seed", __DIR__)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "first_run_#{System.unique_integer([:positive])}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    # The REAL tracked bundle as the seed tree — what a fill copies from.
    original_seed_path = Application.get_env(:arca, :seed_path)
    Application.put_env(:arca, :seed_path, @seed_root)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)

      if original_seed_path,
        do: Application.put_env(:arca, :seed_path, original_seed_path),
        else: Application.delete_env(:arca, :seed_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  # Copy a tracked bundle version in and register it, the way a fill does.
  defp stage_and_register(ctx, unit) do
    segments = Compendium.ComponentPath.version_dir("r", "local", unit.name, unit.version)

    with :ok <- Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), segments) do
      Compendium.Registry.register_from_arca(ctx, segments)
    end
  end

  # Bind `entry_id` to `ref`'s `api_key` need through the walk.
  defp bind!(ctx, ref, entry_id) do
    {:ok, walk_plan} = Sanctum.Consent.Plan.plan(ctx, %{ref: ref})
    decisions = %{ref: ref, bindings: [%{need: "api_key", entry_id: entry_id}]}
    {:ok, preview} = Sanctum.Consent.Commit.preview(ctx, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(ctx, %{
        decisions: decisions,
        plan_token: walk_plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: walk_plan.expected_consent_revision
      })
  end

  test "the tracked bundle registers, bootstraps and loads from its caps blocks", %{ctx: ctx} do
    brains =
      Enum.map(Aqua.Models.brains(), fn "r:local." <> name ->
        SeedBundle.local_unit!("r", name)
      end)

    files = SeedBundle.local_unit!("r", "files")
    http = SeedBundle.local_unit!("r", "http")

    for unit <- brains ++ [files, http] do
      assert {:ok, _} = stage_and_register(ctx, unit), unit.rel
    end

    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert files.ref in minted
    assert http.ref in minted
    for unit <- brains, do: assert(unit.ref in minted, "#{unit.ref} not minted")

    # Each brain's need, its provider's key, reads not ready until an
    # entry is bound, and an attach-only entry, which the brain is never
    # handed, meets it: CYFR attaches it.
    for unit <- brains do
      [need] = Prima.Manifest.Needs.from_manifest(unit.manifest)
      {:ok, plan} = Compendium.Component.setup_plan(ctx, unit.ref)
      refute plan.ready, unit.ref

      assert Enum.any?(plan.consent.needs, &(&1[:need] == need.name and not &1.satisfied)),
             unit.ref
    end

    openai = Enum.find(brains, &(&1.name == "openai"))
    [need] = Prima.Manifest.Needs.from_manifest(openai.manifest)

    {:ok, attached} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "Attached OpenAI",
        kind: "api_key",
        provider_hint: need.qualifier,
        fields: %{"OPENAI_API_KEY" => "sk-first-run-attached"},
        destination: %{"hosts" => need.hosts}
      })

    bind!(ctx, openai.ref, attached.id)
    assert {:ok, %{ready: true}} = Compendium.Component.setup_plan(ctx, openai.ref)

    # Each minted consent loads through the production source, and the
    # blob's ingress edge carries the manifest's declared ask.
    {:ok, [files_profile]} =
      Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "r:local.files")

    {:ok, files_entry} = Compendium.Registry.get_latest(ctx, "files", "local", "r")
    {:ok, files_live} = Compendium.Activation.resolve_verified(ctx, files_entry)

    assert {:ok, files_auth, _} =
             Loader.load_root(ctx, files_profile, live: {:ok, files_live})

    # The shipped grant is data/ only — entries/ is an explicit, rare
    # capability, not a file tool's default reach.
    assert files_auth.resources.storage.paths == ["data/"]
    assert "write" in files_auth.resources.storage.actions

    {:ok, [http_profile]} =
      Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "r:local.http")

    {:ok, http_entry} = Compendium.Registry.get_latest(ctx, "http", "local", "r")
    {:ok, http_live} = Compendium.Activation.resolve_verified(ctx, http_entry)

    assert {:ok, http_auth, _} =
             Loader.load_root(ctx, http_profile, live: {:ok, http_live})

    assert http_auth.resources.egress.domains == ["*"]
    # The one reagent allowed plaintext says so explicitly.
    assert Enum.sort(http_auth.resources.egress.schemes) == ["http", "https"]
    assert Prima.Authority.limits(http_auth).rate_limit == %{requests: 60, window: "1m"}
  end

  test "a needs-declaring reagent is not ready until its vault entry binds", %{ctx: ctx} do
    # The moonmoon69 re-release shape, published as a synthetic reagent
    # so CI needs no registry pull.

    manifest = %{
      "name" => "llm",
      "version" => "1.1.0",
      "publisher" => "local",
      "needs" => %{
        "api_key" => %{
          "type" => "api_key:anthropic.com",
          "reason" => "to call the Anthropic API with your key",
          "fields" => ["ANTHROPIC_API_KEY"],
          "hosts" => ["api.anthropic.com"]
        }
      },
      "caps" => %{
        "egress" => %{"domains" => ["api.anthropic.com"], "methods" => ["GET", "POST"]},
        "limits" => %{"timeout" => "3m"}
      }
    }

    Cyfr.Test.SeedBundle.isolate_from!(Application.get_env(:arca, :seed_path))

    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "llm", "1.1.0",
        manifest: manifest,
        wasm: Cyfr.Test.Guests.wasm(:reagent),
        files: guest_wit()
      )

    {:ok, %{minted: minted}} = Bootstrap.run(ctx)
    assert "r:local.llm" in minted

    {:ok, plan} = Compendium.Component.setup_plan(ctx, "r:local.llm")
    refute plan.ready
    assert Enum.any?(plan.consent.needs, &(&1[:need] == "api_key" and not &1.satisfied))

    # The operator creates a vault entry and binds it through the walk.
    {:ok, entry} =
      Sanctum.TestContext.create_vault(ctx, %{
        name: "My Anthropic",
        kind: "api_key",
        # The provider the reagent's need names.
        provider_hint: "anthropic.com",
        fields: %{"ANTHROPIC_API_KEY" => "sk-first-run"},
        # The case reads the key back, so the entry is disclosed.
        destination: %{"hosts" => ["api.anthropic.com"]},
        disclose: true
      })

    bind!(ctx, "r:local.llm", entry.id)

    {:ok, plan} = Compendium.Component.setup_plan(ctx, "r:local.llm")
    assert plan.ready

    # And the projected field dispenses through the vault path.
    {:ok, [profile]} =
      Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "r:local.llm")

    {:ok, entry_row} = Compendium.Registry.get_latest(ctx, "llm", "local", "r")
    {:ok, live} = Compendium.Activation.resolve_verified(ctx, entry_row)

    assert {:ok, auth, _} =
             Loader.load_root(ctx, profile, live: {:ok, live})

    use = %{
      root_execution_id: "exec_first_run",
      profile_id: auth.profile_id,
      consent_id: auth.consent_id
    }

    assert {:ok, secrets} = Sanctum.VaultReader.fetch(ctx, auth.resources.vault, use)
    assert secrets == %{"ANTHROPIC_API_KEY" => "sk-first-run"}
  end

  # The reagent guest's WIT folder as a unit's files: registration reads it
  # beside the component.
  defp guest_wit do
    for {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
        do: {Enum.join(segments, "/"), bytes}
  end
end
