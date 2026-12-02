# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Integration.Locus.EmbedTest do
  @moduledoc """
  A reagent that embeds libraries, built for real by the Locus builds
  service over the signed build wire (`Cyfr.Test.LocusService`),
  registered with the entry tool and run on the runtime's runner through
  the execution tool: its typed call into each library answers; a library
  runs on its own as an ordinary reagent with none; the reagent published
  with the entry tool's push to a registry (`Cyfr.Test.RegistryStub`) and
  pulled back registers with its count; and a rebuild at the same
  version, from one library to two, registers again with its count bound
  to the new bytes and their release digest, so the run that follows
  holds the memories the second library needs.

  The libraries are `tests/wasm/embed/`'s, published as a pull publishes
  a reagent; the reagent that embeds them is scaffolded as an author
  scaffolds one and given the fixture's sources, whose world imports
  each library's interface. `Compendium.EmbedsTest` holds the refusals.
  """
  use ExUnit.Case, async: false

  alias Compendium.Builds.Provider, as: Build
  alias Compendium.{EntryPath, Registry, ReleaseDigest}
  alias Cyfr.Test.{LocusService, RegistryStub}

  @moduletag :requires_rust
  # Each real build starts with a fresh Cargo home: a cold registry download
  # can outlast the repo's ownership timeout while this test holds its connection.
  @timeout_ms 1_200_000
  @moduletag timeout: @timeout_ms, ownership_timeout: @timeout_ms

  @embed Path.expand("../../../../../tests/wasm/embed", __DIR__)
  @reference "r:local.averages:0.1.0"
  @base EntryPath.version_dir("r", "local", "averages", "0.1.0")

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # The athanor's storage, in a directory of the test's own, and the
    # registry the reagent is pushed to and pulled back from.
    {:ok, stub} = RegistryStub.start(tags)

    ctx = %{Sanctum.TestContext.local(:api) | athanor_id: Prima.UUID7.generate_id("ath")}
    Arca.Test.Actor.athanor!(ctx.athanor_id)
    :ok = Arca.ensure_roots(Sanctum.Context.actor(ctx))
    Cyfr.Test.SeedBundle.isolate!()

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(ctx.instance, ctx.athanor_id)
      )
    end)

    # Registered after the restore, so it runs before it: the builds'
    # registrations stop while the tree they write is still theirs.
    Cyfr.Test.Sandbox.stop_work_on_exit()
    LocusService.configure!()
    Sanctum.TestContext.ready!(ctx.athanor_id)

    for name <- ~w(indicators stats) do
      {:ok, _} =
        Registry.publish_bytes(
          ctx,
          File.read!(Path.join(@embed, name <> ".wasm")),
          %{
            name: name,
            version: "0.1.0",
            description: "A library",
            manifest:
              Jason.encode!(%{"name" => name, "version" => "0.1.0", "description" => name})
          },
          unit_files: [{["wit", name <> ".wit"], wit(name)}]
        )
    end

    # The reagent, as an author creates one, given the fixture's crate.
    assert {:ok, %{reference: @reference}} =
             Compendium.Scaffold.create(ctx, "averages", "r", "0.1.0")

    for file <- ~w(Cargo.toml Cargo.lock) do
      :ok = put(ctx, ["src", file], File.read!(Path.join([@embed, "embedder", file])))
    end

    {:ok, ctx: ctx, registry: stub[:registry], agent: stub[:agent]}
  end

  defp wit(crate), do: File.read!(Path.join([@embed, crate, "wit", crate <> ".wit"]))
  defp digest(name), do: Prima.Digest.sha256(File.read!(Path.join(@embed, name <> ".wasm")))
  defp put(ctx, rel, content), do: Arca.put(Sanctum.Context.actor(ctx), @base ++ rel, content)

  # The reagent's sources and manifest: its world and its lib.rs, and the
  # libraries `embeds` pins, by name.
  defp sources!(ctx, world, lib_rs, libraries) do
    :ok = put(ctx, ["src", "wit", "world.wit"], world)
    :ok = put(ctx, ["src", "src", "lib.rs"], lib_rs)

    manifest = %{
      "name" => "averages",
      "version" => "0.1.0",
      "publisher" => "local",
      "description" => "Averages through its libraries",
      "embeds" =>
        for(
          name <- libraries,
          do: %{"reference" => "r:local.#{name}:0.1.0", "digest" => digest(name)}
        )
    }

    :ok = put(ctx, [EntryPath.manifest_name()], Jason.encode!(manifest))
  end

  defp two_libraries!(ctx) do
    sources!(
      ctx,
      wit("embedder"),
      File.read!(Path.join([@embed, "embedder", "src", "lib.rs"])),
      ~w(indicators stats)
    )
  end

  # The same reagent with the indicators library alone.
  defp one_library!(ctx) do
    world = """
    package test:embedder@0.1.0;

    world reagent {
        import test:indicators/api@0.1.0;

        export api: interface {
            ema: func(series: list<f64>, period: u32) -> list<f64>;
        }
    }
    """

    lib_rs = """
    wit_bindgen::generate!({ path: "wit", world: "reagent", generate_all });

    use exports::api::Guest;

    struct Reagent;

    impl Guest for Reagent {
        fn ema(series: Vec<f64>, period: u32) -> Vec<f64> {
            test::indicators::api::ema(&series, period)
        }
    }

    export!(Reagent);
    """

    sources!(ctx, world, lib_rs, ~w(indicators))
  end

  # Build it with the build tool, then register it with the entry tool,
  # as the build's own registration would, and answer its row.
  defp build_and_register!(ctx) do
    assert {:ok, %{status: "compiled", digest: built}} =
             Build.handle("build", ctx, %{"action" => "compile", "reference" => @reference})

    assert {:ok, _} = Compendium.Providers.Entry.handle(ctx, %{"action" => "register"})
    assert {:ok, row} = Registry.get(ctx, "averages", "0.1.0", "local", "r")
    assert row.digest == built
    row
  end

  # `ref`'s owner grant through the consent walk, as a person makes it.
  defp grant!(ctx, ref) do
    person = %{Sanctum.TestContext.local(:prism) | athanor_id: ctx.athanor_id}
    decisions = %{ref: ref}
    {:ok, plan} = Sanctum.Consent.Plan.plan(person, %{ref: ref})
    {:ok, preview} = Sanctum.Consent.Commit.preview(person, decisions)

    {:ok, _} =
      Sanctum.Consent.Commit.commit(person, %{
        decisions: decisions,
        plan_token: plan.plan_token,
        proof: preview.proof,
        commit_digest: preview.commit_digest,
        expected_consent_revision: plan.expected_consent_revision
      })

    :ok
  end

  defp run!(ctx, reference, function, args) do
    assert {:ok, result} =
             Opus.Provider.handle("execution", ctx, %{
               "action" => "run",
               "reference" => reference,
               "function" => function,
               "args" => args
             })

    output(result)
  end

  defp output(%{output: output}) when is_binary(output), do: Jason.decode!(output)
  defp output(%{output: output}), do: output
  defp output(%{result: result}), do: output(%{output: result})

  # The pins a row's manifest names, and that its bytes hold each of them.
  defp pins!(ctx, row) do
    {:ok, bytes} = Registry.get_blob(ctx, row.digest)
    {:ok, validation} = Prima.Wasm.validate(bytes)
    pins = Prima.Manifest.Embeds.from_manifest(row.manifest)
    assert {:ok, length(pins)} == Prima.Manifest.Embeds.verify(validation, pins)
    pins
  end

  # Published with the entry tool's push under the person's namespace, and
  # pulled back with its pull: the row the pull registers.
  defp publish_and_pull!(ctx, registry, agent) do
    {person, user} = Sanctum.TestContext.person!(ctx, %{email: "averages@example.com"})
    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(person.instance, user, "alice")

    :ok =
      Compendium.Registry.CredentialStore.put_push_token(
        person,
        registry,
        "alice",
        "tok_averages",
        "personal"
      )

    RegistryStub.allow(agent, ["Bearer tok_averages"])

    assert {:ok, _} =
             Compendium.Providers.Entry.handle(person, %{
               "action" => "push",
               "reference" => @reference
             })

    assert {:ok, _} =
             Compendium.Providers.Entry.handle(person, %{
               "action" => "pull",
               "reference" => "#{registry}/alice/r/averages:0.1.0"
             })

    assert {:ok, pulled} = Registry.get(person, "averages", "0.1.0", "alice", "r")
    pulled
  end

  test "a two-library reagent is built, registered, run, pushed and pulled back, and its typed " <>
         "call into each answers",
       %{ctx: ctx, registry: registry, agent: agent} do
    :ok = two_libraries!(ctx)
    row = build_and_register!(ctx)

    assert length(pins!(ctx, row)) == 2
    assert {:ok, row.release_digest} == ReleaseDigest.compute(row.digest, row.manifest)

    :ok = grant!(ctx, "r:local.averages")

    assert run!(ctx, @reference, "api#ema", %{"series" => [1, 3, 5], "period" => 1}) ==
             [1.0, 3.0, 5.0]

    assert run!(ctx, @reference, "api#mean", %{"series" => [1, 2, 3, 6]}) == 3.0

    # A library is an ordinary reagent too, which runs with none.
    :ok = grant!(ctx, "r:local.indicators")

    assert run!(ctx, "r:local.indicators:0.1.0", "test:indicators/api@0.1.0#ema", %{
             "series" => [2, 4],
             "period" => 3
           }) == [2.0, 3.0]

    # Published and pulled back, the built bytes register with their count.
    pulled = publish_and_pull!(ctx, registry, agent)
    assert pulled.digest == row.digest
    assert pins!(ctx, pulled) == pins!(ctx, row)
    assert length(pins!(ctx, pulled)) == 2
  end

  test "a same-version rebuild registers again with its count bound to the new bytes and digest",
       %{ctx: ctx} do
    :ok = one_library!(ctx)
    first = build_and_register!(ctx)
    assert [%{reference: "r:local.indicators:0.1.0"}] = pins!(ctx, first)

    :ok = grant!(ctx, "r:local.averages")
    assert run!(ctx, @reference, "api#ema", %{"series" => [4], "period" => 2}) == [4.0]

    # The same version, rebuilt with a second library.
    :ok = two_libraries!(ctx)
    second = build_and_register!(ctx)

    assert second.version == first.version
    refute second.digest == first.digest
    refute second.release_digest == first.release_digest
    assert length(pins!(ctx, second)) == 2
    assert {:ok, second.release_digest} == ReleaseDigest.compute(second.digest, second.manifest)

    # Its run holds the third memory the second library needs, which the
    # first count would have refused.
    assert run!(ctx, @reference, "api#mean", %{"series" => [2, 4]}) == 3.0
  end
end
