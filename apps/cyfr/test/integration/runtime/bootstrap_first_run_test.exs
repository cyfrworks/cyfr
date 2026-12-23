# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.BootstrapFirstRunTest do
  @moduledoc """
  The fresh-install acceptance arc over the REAL tracked bundle: the
  shipped reagents register from the repo tree and each stands at once on
  the authority its caps block grants.

  Aqua's brains, the shipped model reagents `r:local.openai` and
  `r:local.openrouter`, come from the seed tree, each declaring its
  provider's key unbound with the rule CYFR attaches it by. A
  needs-declaring reagent runs at once, and its read of its key asks the
  person the line for it: a run nobody watches stops there, leaving its
  question. The full first run over the bundle is
  `Sanctum.Provisioning`'s closure test.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.SeedBundle
  alias Prima.Authority.Blob

  @seed_root Path.expand("../../../../../seed", __DIR__)
  @probe Path.expand("../../../../../tests/wasm/probe/probe.wasm", __DIR__)
  @probe_wit Path.expand("../../../../../tests/wasm/probe/wit", __DIR__)
  @in_turn "test:probe/api@0.1.0#in-turn"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_path = Path.join(System.tmp_dir!(), "first_run_#{System.unique_integer([:positive])}")
    original_storage = Application.get_env(:arca, :test_storage)
    Application.put_env(:arca, :test_storage, {:local, test_path})

    # The REAL tracked bundle as the seed tree — what a fill copies from.
    original_seed_path = Application.get_env(:arca, :seed_path)
    Application.put_env(:arca, :seed_path, @seed_root)

    on_exit(fn ->
      File.rm_rf!(test_path)

      if original_storage,
        do: Application.put_env(:arca, :test_storage, original_storage),
        else: Application.delete_env(:arca, :test_storage)

      if original_seed_path,
        do: Application.put_env(:arca, :seed_path, original_seed_path),
        else: Application.delete_env(:arca, :seed_path)
    end)

    {:ok, ctx: Sanctum.TestContext.local(:prism)}
  end

  # Copy a tracked bundle version in and register it, the way a fill does.
  defp stage_and_register(ctx, unit) do
    segments = Compendium.EntryPath.version_dir("r", "local", unit.name, unit.version)

    with :ok <- Arca.Overlay.pull_shipped(Sanctum.Context.actor(ctx), segments) do
      Compendium.Registry.register_from_arca(ctx, segments)
    end
  end

  # The root authority a run of `ref` stands on, from its manifest.
  defp root!(ctx, ref) do
    assert {:ok, %{authority: authority}} = Opus.Admission.root(ctx, ref), ref
    authority
  end

  test "the tracked bundle registers, and each reagent stands on its caps block at once", %{
    ctx: ctx
  } do
    brains =
      Enum.map(Aqua.Models.brains(), fn "r:local." <> name ->
        SeedBundle.local_unit!("r", name)
      end)

    files = SeedBundle.local_unit!("r", "files")
    http = SeedBundle.local_unit!("r", "http")
    actions = SeedBundle.local_unit!("r", "github-actions")

    for unit <- brains ++ [files, http, actions] do
      assert {:ok, _} = stage_and_register(ctx, unit), unit.rel
    end

    # Each brain's need, its provider's key, is on its root unbound, with
    # the rule CYFR attaches it by: the entry a call uses is the one the
    # person's answer to its credential line names.
    for unit <- brains do
      [need] = Prima.Manifest.Needs.from_manifest(unit.manifest)

      assert {:ok, %{provider: provider, fields: fields, attach: attach}} =
               Blob.Edge.need(root!(ctx, unit.ref).resources, need.name)

      assert {provider, fields} == {need.qualifier, need.fields}, unit.ref
      assert attach, unit.ref
    end

    files_auth = root!(ctx, files.ref)

    # The shipped grant is data/ only — entries/ is an explicit, rare
    # capability, not a file tool's default reach.
    assert files_auth.resources.storage.paths == ["data/"]
    assert "write" in files_auth.resources.storage.actions

    http_auth = root!(ctx, http.ref)

    assert http_auth.resources.egress.domains == ["*"]
    # The one reagent allowed plaintext says so explicitly.
    assert Enum.sort(http_auth.resources.egress.schemes) == ["http", "https"]
    assert Prima.Authority.limits(http_auth).rate_limit == %{requests: 60, window: "1m"}

    actions_auth = root!(ctx, actions.ref)

    # It reads GitHub's API alone and keeps one file of its own; its key is
    # a need CYFR attaches, asked for only by a call that names it.
    assert actions_auth.resources.egress.domains == ["api.github.com"]
    assert actions_auth.resources.egress.methods == ["GET"]
    assert actions_auth.resources.storage.paths == ["data/github-actions/watchers.json"]
    assert Enum.sort(actions_auth.resources.storage.actions) == ["read", "write"]

    assert {:ok, %{attach: attach}} = Blob.Edge.need(actions_auth.resources, "github")
    assert attach
  end

  test "a needs-declaring reagent runs at once, and its read of its key asks the line for it",
       %{ctx: ctx} do
    # The moonmoon69 re-release shape, published as a synthetic reagent
    # so CI needs no registry pull; its bytes are the runner's test
    # reagent, which makes the calls it is handed. The need has no attach
    # rule: the reagent reads the key itself.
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

    SeedBundle.isolate_from!(Application.get_env(:arca, :seed_path))

    {:ok, _} =
      Arca.Test.UnitFixtures.ship_and_register!(ctx, "r", "local", "llm", "1.1.0",
        manifest: manifest,
        wasm: File.read!(@probe),
        unit_files: probe_wit()
      )

    {person, _user} = Sanctum.TestContext.person!(ctx)
    Sanctum.TestContext.ready!(person.athanor_id)

    on_exit(fn ->
      Prima.Test.Slots.clear_unreaped(
        Opus.Slots,
        Opus.Attempt.slot_key(person.instance, person.athanor_id)
      )
    end)

    Cyfr.Test.Sandbox.stop_work_on_exit()

    # Its need is on its root, unbound.
    assert {:ok, %{provider: "anthropic.com", fields: ["ANTHROPIC_API_KEY"]}} =
             Blob.Edge.need(root!(person, "r:local.llm").resources, "api_key")

    # It runs at once.
    assert {:ok, %{status: :completed, output: %{"results" => []}}} =
             Opus.run_root(person, "r:local.llm:1.1.0", in_turn([]), [])

    # Its read of the key, in a run over the API that nobody watches,
    # stops at the line asking for it, whose question is left on the
    # person's screens.
    id = Prima.UUID7.execution_id()
    call = in_turn([%{"secret" => "ANTHROPIC_API_KEY"}])

    assert {:error, %Prima.Refusal{class: :confirmation_required, message: stopped}} =
             Opus.run_root(Sanctum.TestContext.via(person, :api), "r:local.llm:1.1.0", call,
               execution_id: id
             )

    assert stopped == Opus.Close.stopped_at_line("r:local.llm:1.1.0", {:secret, "api_key"})

    assert [%{line: "secret api_key", state: "left"}] =
             Arca.Repo.all(from(q in Arca.Schemas.Question, where: q.execution_id == ^id))
  end

  # The probe's call that runs `ops` in turn.
  defp in_turn(ops), do: %{"function" => @in_turn, "args" => %{"ops" => ops}}

  # The probe's WIT folder as registration reads it beside the component.
  defp probe_wit do
    for path <- Path.wildcard(Path.join(@probe_wit, "**/*.wit")),
        do: {["wit" | Path.split(Path.relative_to(path, @probe_wit))], File.read!(path)}
  end
end
