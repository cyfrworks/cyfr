# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Files.SeedTest.ListingSeen do
  @moduledoc false
  use Arca.Storage.TestDouble

  # Every recursive listing is told to the process that asked for it.
  def list_recursive(actor, path) do
    send(self(), {:listed, path})
    Arca.Adapters.Local.list_recursive(actor, path)
  end
end

defmodule Aqua.Files.SeedTest do
  @moduledoc """
  Aqua seeds an athanor itself (`Aqua.Files.Seed`): the first read of its
  agents copies the shipped tree in under the athanor's claim and indexes
  it, a second read seeds nothing, a shipped soul that is not well-formed
  seeds nothing and says so, and the boot's re-sync keeps a unit the
  person edited and brings one an earlier release shipped to the
  release's.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Arca.ProvisioningClaims, as: Claims
  alias Aqua.Files.Path, as: AquaPath

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    base = Path.join(System.tmp_dir!(), "aqua_seed_#{System.unique_integer([:positive])}")
    seed = Path.join(base, "seed")
    template = Path.join(seed, "aqua")

    Prima.Test.Env.put_app_env(:arca, :test_storage, {:local, Path.join(base, "data")})
    Prima.Test.Env.put_app_env(:arca, :seed_path, seed)
    on_exit(fn -> File.rm_rf!(base) end)

    File.mkdir_p!(Path.join(template, "crew"))

    File.write!(Path.join(template, "aqua.md"), """
    ---
    title: A.Q.U.A.
    ---

    the shipped soul
    """)

    File.write!(Path.join(template, "crew/scribe.md"), """
    ---
    title: Scribe
    description: writes things
    ---
    """)

    ctx = Sanctum.TestContext.local()
    {:ok, template: template, ctx: ctx, actor: Sanctum.Context.actor(ctx)}
  end

  test "the first read of a fresh athanor's agents seeds Aqua once; a second seeds nothing", %{
    ctx: ctx,
    actor: actor
  } do
    assert {:error, :not_found} = Arca.get(actor, AquaPath.soul_file())
    assert {:ok, []} = Arca.AgentStorage.list(actor)

    assert {:ok, rows} = Aqua.Files.Index.list(ctx)
    assert Enum.map(rows, & &1.name) == ["aqua", "scribe"]

    assert {:ok, "---\ntitle: A.Q.U.A.\n---\n\nthe shipped soul\n"} =
             Arca.get(actor, AquaPath.soul_file())

    # The seed held the athanor's claim under its own kind, and let it go.
    assert {:ok, %{entry_kind: "aqua_seed", fence: fence, outcome: "released"}} =
             Claims.current(actor)

    # The person's first pack is made with it.
    assert {:ok, packs} = Aqua.Files.Packs.list(ctx)
    assert Aqua.Files.Packs.mine() in Enum.map(packs, & &1.name)

    # A seed already made answers at once: no claim is taken again.
    assert {:ok, ^rows} = Aqua.Files.Index.list(ctx)
    assert :ok = Aqua.Files.Seed.ensure(ctx)
    assert {:ok, %{entry_kind: "aqua_seed", fence: ^fence}} = Claims.current(actor)
  end

  # The pane's roster and the `aqua` tool's list are reads of the agents
  # too: on a fresh athanor each names the soul first, so the panel's
  # message box is open, not an empty roster's.
  test "a fresh athanor's roster read seeds Aqua: the soul heads it, its crew after", %{
    ctx: ctx,
    actor: actor
  } do
    # Filled, so the read asks for no fill of its own.
    Sanctum.TestContext.ready!(ctx.athanor_id)
    assert {:ok, []} = Arca.AgentStorage.list(actor)

    assert [%{"name" => "aqua", "title" => "A.Q.U.A."}, %{"name" => "scribe"}] =
             Aqua.roster(ctx)
  end

  test "a fresh athanor's list through the aqua tool seeds Aqua and names its soul", %{
    ctx: ctx,
    actor: actor
  } do
    Sanctum.TestContext.ready!(ctx.athanor_id)
    assert {:ok, []} = Arca.AgentStorage.list(actor)

    assert {:ok, %{guides: guides}} =
             Aqua.Providers.Aqua.handle("aqua", ctx, %{"action" => "list"})

    assert ["aqua", "scribe" | _guides] = Enum.map(guides, & &1.name)
  end

  # The index answers first: a seeded athanor with agents has no unit
  # listed on a read of its agents or a turn's admission.
  test "a read in a seeded athanor with agents lists no units", %{ctx: ctx, actor: actor} do
    _athanor = Sanctum.TestContext.ready!(ctx.athanor_id)
    assert {:ok, [_soul, _scribe]} = Aqua.Files.Index.list(ctx)
    Prima.Test.Env.put_app_env(:arca, :test_storage_adapter, Aqua.Files.SeedTest.ListingSeen)

    assert [%{"name" => "aqua"}, %{"name" => "scribe"}] = Aqua.roster(ctx)
    assert :ok = Aqua.Files.Seed.ensure(ctx)
    refute_received {:listed, _path}

    # The hook sees a listing of the units when one is made.
    assert {:ok, _statuses} = Arca.Overlay.unit_statuses(actor, "aqua")
    assert_received {:listed, _path}
  end

  test "a shipped soul that is not well-formed seeds nothing and says so", %{
    ctx: ctx,
    actor: actor,
    template: template
  } do
    File.rm!(Path.join(template, "aqua.md"))

    {answer, log} = with_log(fn -> Aqua.Files.Seed.ensure(ctx) end)
    assert answer == {:error, {:aqua_template, :template_missing}}
    assert log =~ "not seeded"

    # A read reads what the athanor holds: nothing.
    assert {:ok, []} = Aqua.Files.Index.list(ctx)
    assert {:ok, []} = Arca.AgentStorage.list(actor)
    assert {:error, :not_found} = Arca.get(actor, AquaPath.crew_file("scribe"))
  end

  test "a claim another attempt holds seeds nothing and is answered as busy", %{
    ctx: ctx,
    actor: actor
  } do
    {:ok, _held} = Claims.claim(actor, "boot_elsewhere/seed_held", "first_need", 60_000, :none)

    assert {:error, :provisioning_busy} = Aqua.Files.Seed.ensure(ctx)
    assert {:error, :not_found} = Arca.get(actor, AquaPath.soul_file())
  end

  # An athanor that holds Aqua's files is seeded, whatever its index
  # holds: a soul the person left unparseable, with no crew, indexes no
  # agent, and a read neither seeds again nor takes the claim, nor does any
  # seed write over that soul.
  test "an athanor holding an unparseable soul and no crew is seeded: a read takes no claim, " <>
         "and no seed writes over the soul",
       %{ctx: ctx, actor: actor, template: template} do
    # Aqua ships with no crew here.
    File.rm!(Path.join(template, "crew/scribe.md"))
    _athanor = Sanctum.TestContext.ready!(ctx.athanor_id)
    assert {:ok, [%{name: "aqua"}]} = Aqua.Files.Index.list(ctx)

    unparseable = "---\ntitle: [the person's own words\n---\n"
    :ok = Arca.put(actor, AquaPath.soul_file(), unparseable)
    assert {:ok, []} = Aqua.Files.Index.list(ctx)
    assert {:ok, []} = Arca.AgentStorage.list(actor)
    assert {:ok, %{entry_kind: "aqua_seed", fence: fence}} = Claims.current(actor)

    assert :ok = Aqua.Files.Seed.ensure(ctx)
    assert [%{"name" => "aqua"}] = Aqua.roster(ctx)
    assert :ok = Aqua.Files.Seed.ensure(ctx)
    assert {:ok, %{fence: ^fence}} = Claims.current(actor)

    # The boot's re-sync, a seed of its own, keeps it too.
    assert :ok = Aqua.Files.Seed.sync(Arca.Test.SuiteBoot.instance())
    assert {:ok, ^unparseable} = Arca.get(actor, AquaPath.soul_file())
  end

  test "the boot's re-sync brings a soul an earlier release shipped to the release's words",
       %{ctx: ctx, actor: actor} do
    _athanor = Sanctum.TestContext.ready!(ctx.athanor_id)
    assert :ok = Aqua.Files.Seed.ensure(ctx)

    alpha22 = File.read!(Path.expand("../../support/fixtures/aqua_alpha22.md", __DIR__))
    :ok = Arca.put(actor, AquaPath.soul_file(), alpha22)

    assert :ok = Aqua.Files.Seed.sync(Arca.Test.SuiteBoot.instance())

    assert {:ok, %{prompt: "the shipped soul"}} = Aqua.Files.Agent.get(ctx, "aqua")
    assert {:ok, %{entry_kind: "aqua_seed", outcome: "released"}} = Claims.current(actor)
  end

  test "the boot's re-sync keeps a unit the person edited", %{ctx: ctx, actor: actor} do
    # The re-sync walks the filled athanors.
    _athanor = Sanctum.TestContext.ready!(ctx.athanor_id)
    assert :ok = Aqua.Files.Seed.ensure(ctx)

    edited = "---\ntitle: A.Q.U.A.\n---\n\nthe person's own words\n"
    :ok = Arca.put(actor, AquaPath.soul_file(), edited)

    assert :ok = Aqua.Files.Seed.sync(Arca.Test.SuiteBoot.instance())

    assert {:ok, ^edited} = Arca.get(actor, AquaPath.soul_file())
    assert {:ok, %{entry_kind: "aqua_seed", outcome: "released"}} = Claims.current(actor)
  end
end
