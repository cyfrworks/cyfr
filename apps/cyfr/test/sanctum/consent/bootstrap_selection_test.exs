# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Consent.BootstrapSelectionTest do
  @moduledoc """
  A shipped reagent's baseline consent selects, on its edge to a shipped
  reagent with a credential need, that dependency's default profile — so
  the key a person binds on the dependency is what the dependent runs it
  with. The repository's seed ships no reagent that names another, so the
  seed here ships one of the test's, `r:local.lister`, naming the brain
  `r:local.openai`, as an operator's seed may. Aqua's grant names no
  brain, so it selects none: a turn's model call runs under the brain's
  own grant. The repository's seed names no crew member Aqua runs on, so
  the seed here seats it on one (`Cyfr.Test.SeedBundle.seat!/2`). A
  person's own reagent is not machine-minted. A boot re-mints a
  bootstrap-only consent that lacks the selections its dependencies
  offer, or whose closure the seed moved, and leaves a person's consent
  and a person's closure alone.
  """

  use ExUnit.Case, async: false

  alias Arca.ConsentStorage
  alias Sanctum.Consent.{Bootstrap}

  @repo_root Path.expand("../../../../..", __DIR__)
  @bundle Path.join(@repo_root, "seed/entries")
  @aqua "agent:local.aqua"
  @brain "r:local.openai"
  @list "r:local.lister"

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    test_dir =
      Path.join(System.tmp_dir!(), "cyfr_selection_#{System.unique_integer([:positive])}")

    seed_dir = Path.join(test_dir, "seed")
    copy_bundle!(Path.join(seed_dir, "entries"))
    ship_lister!(Path.join([seed_dir, "entries", "local", "r", "lister", "1.0.0"]))
    File.cp_r!(Path.join(@repo_root, "seed/aqua"), Path.join(seed_dir, "aqua"))
    :ok = Cyfr.Test.SeedBundle.seat!(seed_dir)

    prev_base = Application.get_env(:arca, :base_path)
    prev_seed = Application.get_env(:arca, :seed_path)
    Application.put_env(:arca, :base_path, test_dir)
    Application.put_env(:arca, :seed_path, seed_dir)

    on_exit(fn ->
      Application.put_env(:arca, :base_path, prev_base)
      Application.put_env(:arca, :seed_path, prev_seed)
      File.rm_rf!(test_dir)
    end)

    {:ok, athanor} =
      Sanctum.Tenancy.Athanors.create(%{
        name: "Selection",
        slug: "selection-#{System.unique_integer([:positive])}",
        owner_user_id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
        created_by: "system"
      })

    ctx = Sanctum.Context.internal(user_id: "_seed", athanor_id: athanor.id, scope: :athanor)
    {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), "entries")
    {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), "aqua")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)

    {:ok, ctx: ctx}
  end

  defp head!(ctx, ref) do
    {:ok, [profile]} = Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), ref)
    {:ok, row, refs} = ConsentStorage.get_head(Sanctum.Context.actor(ctx), profile.id)
    {profile, row, refs}
  end

  defp edge!(policy, from, to) do
    {:ok, blob} = Prima.Authority.Blob.parse(policy)
    {:ok, edge} = Prima.Authority.Blob.lookup_edge(blob, from, to, "")
    edge
  end

  test "a shipped reagent selects its dependency's default profile; Aqua's grant selects no brain",
       %{ctx: ctx} do
    {:ok, %{minted: minted, revised: []}} = Bootstrap.run(ctx)
    assert @aqua in minted and @brain in minted and @list in minted

    {brain, brain_head, brain_refs} = head!(ctx, @brain)
    assert brain.label == "default" and brain.kind == :owner
    assert brain_refs == []
    assert edge!(brain_head.resolved_policy, @brain, "@ingress") |> then(& &1.vault) == nil

    {_list, list_head, list_refs} = head!(ctx, @list)

    # Each selection is stored as its own binding's row: the lender's label,
    # and no entry of the athanor's own and no share.
    assert list_refs != []
    assert "#{@list}|#{@brain}|default" in Enum.map(list_refs, & &1.binding_key)

    for ref <- list_refs do
      assert %{via_label: "default", vault_entry_id: nil, share_id: nil} = ref
    end

    edge = edge!(list_head.resolved_policy, @list, @brain)
    assert edge.vault == %{via: %{label: "default", binding_digest: nil}}

    # Aqua's grant names no brain and binds nothing; a dependency without
    # a credential need is not selected.
    {_aqua, aqua_head, aqua_refs} = head!(ctx, @aqua)
    assert aqua_refs == []
    refute Map.has_key?(Jason.decode!(aqua_head.resolved_policy)["nodes"], @brain)
    assert edge!(aqua_head.resolved_policy, @aqua, "r:local.files").vault == nil

    # Idempotent: nothing to mint or revise on the next boot.
    assert {:ok, %{minted: [], revised: []}} = Bootstrap.run(ctx)
  end

  test "a person's own reagent is not machine-minted", %{ctx: ctx} do
    shipped = ["entries", "local", "r", "lister", "1.0.0"]
    mine = ["entries", "local", "r", "mine", "0.1.0"]
    {:ok, manifest} = Arca.get_json(Sanctum.Context.actor(ctx), shipped ++ ["cyfr-manifest.json"])

    Arca.Test.UnitFixtures.lay_unit!(
      ctx,
      mine,
      [
        {"cyfr-manifest.json",
         Jason.encode!(%{manifest | "name" => "mine", "version" => "0.1.0"})}
        | reagent_files()
      ]
    )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, mine)

    {:ok, %{minted: minted, skipped: skipped}} = Bootstrap.run(ctx)
    refute "r:local.mine" in minted
    assert {"r:local.mine", :not_vouched} in skipped

    assert {:ok, []} =
             Arca.ConsentStorage.profiles(Sanctum.Context.actor(ctx), "r:local.mine")
  end

  test "an edited shipped entry is not re-minted", %{ctx: ctx} do
    {:ok, _} = Bootstrap.run(ctx)
    {_brain, first, _} = head!(ctx, @brain)
    version = shipped_version("openai")
    unit = ["entries", "local", "r", "openai", version]
    {:ok, manifest} = Arca.get_json(Sanctum.Context.actor(ctx), unit ++ ["cyfr-manifest.json"])

    :ok =
      Arca.put_json(
        Sanctum.Context.actor(ctx),
        unit ++ ["cyfr-manifest.json"],
        put_in(manifest, ["caps", "egress", "methods"], ["GET", "POST", "DELETE"])
      )

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, unit)
    {:ok, %{minted: [], revised: [], skipped: skipped}} = Bootstrap.run(ctx)
    assert {@brain, :shape_moved} in skipped
    {_, still, _} = head!(ctx, @brain)
    assert still.revision == first.revision
  end

  test "a seed update re-mints a bootstrap-only consent; a person's consent or closure stays", %{
    ctx: ctx
  } do
    {:ok, _} = Bootstrap.run(ctx)
    {_aqua, aqua_first, _} = head!(ctx, @aqua)
    {_, first, _} = head!(ctx, @list)
    old_digest = first.activation |> Jason.decode!() |> Map.fetch!(@brain)

    # A release retires the brain version this athanor holds and ships a
    # new one. Until the athanor takes the new version, its copy of the old
    # one is no longer a shipped path — but it is unchanged and the head
    # names it, so the selection stays and nothing is re-minted.
    seed_dir = Application.get_env(:arca, :seed_path)
    current = shipped_version("openai")
    ship_version!(seed_dir, "openai", current, "9.0.0")
    File.rm_rf!(Path.join([seed_dir, "entries", "local", "r", "openai", current]))

    assert {:ok, :own} =
             Arca.Overlay.unit_status(Sanctum.Context.actor(ctx), [
               "entries",
               "local",
               "r",
               "openai",
               current
             ])

    assert {:ok, %{minted: [], revised: []}} = Bootstrap.run(ctx)
    {_, kept, _} = head!(ctx, @list)
    assert kept.revision == first.revision
    assert %{via: %{label: "default"}} = edge!(kept.resolved_policy, @list, @brain).vault

    # The athanor takes the new release: the assistant's closure moves, and
    # every node of it is the seed's own or unchanged since the head.
    {:ok, _copied} = Arca.Overlay.materialize_shipped(Sanctum.Context.actor(ctx), "entries")
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)

    # The brain's own head re-mints too: its new release widened its
    # caps, and that closure is the seed's alone. The reagent whose
    # closure holds the brain moves with it; Aqua's grant, which names no
    # brain, does not.
    {:ok, %{minted: [], revised: revised}} = Bootstrap.run(ctx)
    assert Enum.sort(revised) == Enum.sort([@brain, @list])
    {_, aqua_still, _} = head!(ctx, @aqua)
    assert aqua_still.revision == aqua_first.revision

    {_, healed, _} = head!(ctx, @list)
    assert healed.revision == first.revision + 1
    assert healed.granted_via == "bootstrap"
    assert healed.shape_digest != first.shape_digest
    new_digest = healed.activation |> Jason.decode!() |> Map.fetch!(@brain)
    assert new_digest != old_digest
    # The selection rides into the re-mint.
    assert %{via: %{label: "default"}} = edge!(healed.resolved_policy, @list, @brain).vault

    # Idempotent once re-minted.
    assert {:ok, %{minted: [], revised: []}} = Bootstrap.run(ctx)

    # A person's own brain release moves the closure again; that closure
    # is not the seed's, so the boot leaves the head where it is.
    own = ["entries", "local", "r", "openai", "9.1.0"]
    shipped = Path.join([seed_dir, "entries", "local", "r", "openai", "9.0.0"])
    manifest = shipped |> Path.join("cyfr-manifest.json") |> File.read!() |> Jason.decode!()

    files =
      for path <- Prima.Test.SourceTree.files!(Path.join(shipped, "**")),
          not File.dir?(path),
          rel = Path.relative_to(path, shipped),
          rel != "cyfr-manifest.json",
          do: {rel, File.read!(path)}

    Arca.Test.UnitFixtures.lay_unit!(ctx, own, [
      {"cyfr-manifest.json",
       manifest
       |> Map.put("version", "9.1.0")
       |> put_in(["caps", "egress", "methods"], ["GET", "POST", "DELETE", "PUT"])
       |> Jason.encode!()}
      | files
    ])

    {:ok, _} = Compendium.Registry.register_from_arca(ctx, own)
    assert {:ok, %{minted: [], revised: [], skipped: skipped}} = Bootstrap.run(ctx)
    assert {@list, :shape_moved} in skipped
    {_, still, _} = head!(ctx, @list)
    assert still.revision == healed.revision
  end

  # A new shipped release of a reagent in the test seed: the current
  # version's files under a new version directory, the manifest bumped and
  # its egress widened so the release digest moves as a real release does.
  defp ship_version!(seed_dir, name, from, to) do
    src = Path.join([seed_dir, "entries", "local", "r", name, from])
    dest = Path.join([seed_dir, "entries", "local", "r", name, to])
    File.cp_r!(src, dest)

    manifest =
      src
      |> Path.join("cyfr-manifest.json")
      |> File.read!()
      |> Jason.decode!()
      |> Map.put("version", to)
      |> put_in(["caps", "egress", "methods"], ["GET", "POST", "DELETE"])

    File.write!(Path.join(dest, "cyfr-manifest.json"), Jason.encode!(manifest))
  end

  # The newest shipped version of the reagent `name`.
  defp shipped_version(name), do: Cyfr.Test.SeedBundle.local_unit!("r", name).version

  # The test's shipped reagent that names the brain, as the retired
  # list-models named every model: a dependency a person's key may bind.
  defp ship_lister!(dir) do
    for {rel, bytes} <- reagent_files() do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, bytes)
    end

    File.write!(
      Path.join(dir, "cyfr-manifest.json"),
      Jason.encode!(%{
        "name" => "lister",
        "version" => "1.0.0",
        "publisher" => "local",
        "description" => "Lists the models of the brain that holds a key",
        "dependencies" => %{
          "static" => [
            %{"ref" => @brain, "optional" => true, "reason" => "the brain whose models it lists"}
          ]
        },
        "caps" => %{"tools" => ["execution.run"], "limits" => %{"timeout" => "1m"}}
      })
    )
  end

  # The test guest's component and the WIT folder that describes it, by
  # path in its version directory.
  defp reagent_files do
    [
      {Compendium.ComponentPath.wasm_name(), Cyfr.Test.Guests.wasm(:reagent)}
      | for(
          {segments, bytes} <- Cyfr.Test.Guests.unit_files(:reagent),
          do: {Path.join(segments), bytes}
        )
    ]
  end

  defp copy_bundle!(dest) do
    @bundle
    |> Path.join("**")
    |> Prima.Test.SourceTree.files!(match_dot: false)
    |> Enum.reject(&(String.contains?(&1, "/target/") or File.dir?(&1)))
    |> Enum.each(fn src ->
      target = Path.join(dest, Path.relative_to(src, @bundle))
      File.mkdir_p!(Path.dirname(target))
      File.cp!(src, target)
    end)
  end
end
