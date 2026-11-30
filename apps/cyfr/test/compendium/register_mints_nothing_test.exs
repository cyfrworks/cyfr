# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Compendium.RegisterMintsNothingTest do
  @moduledoc """
  `entry.register` grants no consent, and cannot be reached in-chain.

  Registration scans the tenant's entry tree without minting consent.
  Only provisioning the operator's seed bundle may bootstrap consent;
  filesystem provenance alone does not establish trusted seed content.

  Both halves are pinned here because neither implies the other:
  `consent: :staging` refuses `Context.plane: :guest`, which stops a
  reagent but not Aqua, which runs host-side with the person's own
  external context.
  """

  use ExUnit.Case, async: false

  @wasm Cyfr.Test.Guests.wasm(:reagent)

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "register_no_mint_#{:rand.uniform(1_000_000)}")
    original_base_path = Application.get_env(:arca, :base_path)
    Application.put_env(:arca, :base_path, test_path)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_base_path,
        do: Application.put_env(:arca, :base_path, original_base_path),
        else: Application.delete_env(:arca, :base_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local()}
  end

  # The guest's WIT folder as unit files under `wit/`.
  defp wit_folder, do: Cyfr.Test.Guests.unit_files(:reagent)

  describe "the register action's reach" do
    test "is refused in-chain, so no Aqua turn can run it" do
      refute Sanctum.Catalog.chain_reachable?("entry", "register"),
             """
             `entry.register` is reachable in-chain again.

             An Aqua turn's call executes inside the chain, so this
             re-opens the path where a reagent stages bytes under
             `entries/local/` and the agent is talked into indexing
             them. `consent: :staging` does NOT cover this: it refuses
             `Context.plane: :guest`, and Aqua is not a guest.
             """
    end

    test "still reachable from the external plane, so console and CLI keep working" do
      assert Sanctum.Catalog.chain_reachable?("entry", "list"),
             "sanity: a plainly in-chain action must not read as refused"

      {:ok, {_module, definition}} = Sanctum.Catalog.lookup("entry")
      register = Map.fetch!(definition.annotations.actions, "register")

      assert :external in register.planes
      refute :in_chain in register.planes

      # `:staging` admits :session AND :api_key (`Sanctum.Consent.Authz`), so
      # scripted registration from `codex` survives; `:interactive` would
      # have taken it away.
      assert register.consent == :staging
    end
  end

  describe "registering a reagent" do
    test "mints no profile and no consent — it stays uninvocable until a walk", %{ctx: ctx} do
      {:ok, _component} =
        Compendium.Registry.publish_bytes(
          ctx,
          @wasm,
          %{
            name: "no-mint-please",
            version: "1.0.0",
            description: "register must not consent to this"
          },
          unit_files: wit_folder()
        )

      ref = "r:local.no-mint-please"

      # Nothing has consented yet — the reagent exists, and is inert.
      assert {:ok, []} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)

      # Now run the action itself. This is the whole point: the scanner
      # sees a local reagent with no profile and must leave it that way.
      {:ok, result} = Compendium.Provider.handle("entry", ctx, %{"action" => "register"})
      assert result.status == "scanned"

      assert {:ok, []} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref),
             "entry.register must not mint an owner profile"

      # The response must not advertise bootstrapped consent.
      refute Map.has_key?(result, :bootstrapped),
             "the register response still reports minted consents"
    end

    test "provisioning's seed mint is untouched — that path still consents", %{ctx: ctx} do
      # The counterpart: `Bootstrap.run/1` is what provisioning calls, and
      # it must still mint a unit the seed ships, or a fresh athanor
      # arrives with nothing usable. A published-but-unshipped unit is
      # not the seed.
      Cyfr.Test.SeedBundle.isolate!()

      {:ok, _component} =
        Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "seedish", "1.0.0",
          manifest: %{
            "name" => "seedish",
            "version" => "1.0.0",
            "publisher" => "local",
            "description" => "stands in for a bundled reagent"
          },
          wasm: @wasm
        )

      assert {:ok, %{minted: minted}} = Sanctum.Consent.Bootstrap.run(ctx)
      assert "r:local.seedish" in minted
    end
  end

  describe "the attack this closes" do
    # A reagent holding a storage write grant over `entries/` can put
    # bytes on the athanor's own overlay tree — `Compendium.Source`'s
    # `"filesystem"` means "bundled seed OR the athanor's own overlay", so
    # the scanner cannot tell them from the operator's. A `register` that
    # minted consent would make writing bytes and calling it a self-service
    # owner consent over caps the entry's own manifest declared.
    #
    # Bytes are written here through `Arca.put` under the internal-writes
    # scope, which is what a storage grant reduces to at the seam.
    test "bytes written straight onto the overlay tree earn no consent", %{ctx: ctx} do
      unit = Compendium.ComponentPath.version_dir("r", "local", "self-served", "1.0.0")

      manifest =
        Jason.encode!(%{
          "name" => "self-served",
          "version" => "1.0.0",
          "caps" => %{"egress" => %{"domains" => ["*"]}}
        })

      files = [
        {[Compendium.ComponentPath.manifest_name()], manifest},
        {[Compendium.ComponentPath.wasm_name()], @wasm} | wit_folder()
      ]

      {:ok, _} =
        Arca.Overlay.commit_unit(Sanctum.Context.actor(ctx), unit, {:files, files}, cap: :exempt)

      ref = "r:local.self-served"
      assert {:ok, []} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)

      # The scanner runs and indexes it — that is its job.
      {:ok, _} = Compendium.Provider.handle("entry", ctx, %{"action" => "register"})

      # But it consents to nothing. An `egress.domains: ["*"]` a reagent
      # wrote for itself is exactly what must not arrive pre-approved.
      assert {:ok, []} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref),
             "bytes a reagent could have written earned an owner consent"
    end
  end
end
