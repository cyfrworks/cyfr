# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AthanorFixture do
  @moduledoc """
  One provisioned or ready athanor per synchronous test module, checked out
  per test with its own fresh copy of the storage tree.

  `prepare!/1` runs once from `setup_all`. It lays the seed bundle, commits
  the person, athanor, shipped units, index rows, consents and bound keys
  into the suite database outside the sandbox, snapshots the athanor's disk
  tree to a read-only template folder and removes the live tree. Its
  `on_exit` purges every committed row for that athanor and person and
  removes the template and seed trees before the next test module runs.

  `checkout!/1` runs in each test's `setup`, after `Cyfr.Test.Sandbox.setup!/1`.
  It registers cleanup before copying the template tree back to the athanor's
  storage path, clears per-athanor ETS caches and registers
  `Cyfr.Test.Sandbox.stop_work_on_exit/0` so background work stops before the
  per-test copy is removed. Every database write the test makes rolls back
  with its sandbox owner; every disk write goes away with its copy.

  Only for `async: false` modules. Tests share one `athanor_id` sequentially
  and must not run concurrently against the same storage path.
  """

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.SeedBundle

  @enforce_keys [:ctx, :user, :athanor, :tree, :template_tree, :seed]
  defstruct [:ctx, :user, :athanor, :tree, :template_tree, :seed]

  @type t :: %__MODULE__{
          ctx: Sanctum.Context.t(),
          user: map() | struct(),
          athanor: struct(),
          tree: Path.t(),
          template_tree: Path.t(),
          seed: Path.t()
        }

  @default_reagents ~w(openai files http)
  @default_bind_keys [{"r:local.openai", %{"OPENAI_API_KEY" => "sk-test"}}]

  @build_supervisors [
    Sanctum.ProvisioningSupervisor,
    Compendium.ProvisioningSupervisor,
    {:opening, Arca.DecisionLog}
  ]

  # Every tenant-owned table `prepare!/1` or an `:after_build` hook can write
  # to, ordered child-before-parent so foreign keys hold on SQLite and Postgres.
  @baseline_athanor_tables ~w(
    consent_vault_refs
    consent_proofs
    consents
    profiles
    share_usage
    shares
    vault_defaults
    vault_entries
    storage_commits
    storage_units
    storage_projection_changes
    storage_projection_roots
    storage_staging
    storage_write_intents
    object_revisions
    object_generations
    fenced_documents
    fenced_document_floors
    agents
    agent_revisions
    entries
    provisioning_claims
    decision_logs
    policy_logs
    outbox_records
    delivery_copies
    consumer_receipts
    rate_windows
    sessions
    turn_steps
    turns
    messages
    threads
    mcp_servers
  )

  @doc """
  Build and snapshot one baseline athanor for the calling module's `setup_all`.

  Options:

    * `:reagents` names shipped reagents passed to `Cyfr.Test.SeedBundle.lay!/1`
      (default `~w(openai files http)`).
    * `:seed_members` holds `{name, opts}` tuples laid via
      `Cyfr.Test.SeedBundle.member!/3` before filling (default `[]`).
    * `:mode` is `:provision` (`Sanctum.Provisioning.provision/3`, default)
      or `:ready` (`shipped!`, `AutoIndexer.scan`, `AgentIndex.sync`,
      `Bootstrap.run` and `Opus.authority_for`).
    * `:person` is `:local` (`Sanctum.TestContext.person!/1`, default),
      `:prism` (`PrismWeb.ConnCase.test_user/0`), or `:loop` (the linked
      GitHub person `Aqua.LoopTest` uses).
    * `:mark_provisioned` marks the athanor provisioned in `:ready` mode
      before filling (default `false`).
    * `:claim_namespace` records the user's claimed namespace with `:prism`
      (default `false`).
    * `:bind_keys` lists `{reagent_ref, secrets}` pairs bound via
      `Sanctum.Test.ConsentFixtures.bind_key!/3` (default binds openai).
    * `:after_build` is an optional 1-arity `fn ctx -> ... end` run before
      snapshotting the storage tree.
  """
  @spec prepare!(keyword()) :: t()
  def prepare!(opts \\ []) when is_list(opts) do
    opts =
      Keyword.validate!(opts,
        reagents: @default_reagents,
        seed_members: [],
        mode: :provision,
        person: :local,
        mark_provisioned: false,
        claim_namespace: false,
        bind_keys: @default_bind_keys,
        after_build: nil
      )

    Arca.Cache.init()
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    :ok = Arca.Instance.enter(instance)

    seed = SeedBundle.lay!(opts[:reagents])

    for {name, member_opts} <- opts[:seed_members] do
      :ok = SeedBundle.member!(seed, name, member_opts)
    end

    template_tree = temp_dir("athanor_template")
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(template_tree) end)

    await_writers!(instance, pool)

    {ctx, user, athanor, tree} =
      try do
        :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :auto)

        {ctx, user, athanor, user_id} = build_person!(opts[:person], opts[:claim_namespace])
        tree = athanor_tree(ctx)

        if File.exists?(tree) do
          raise "#{ctx.athanor_id}'s tree is left from another test"
        end

        ExUnit.Callbacks.on_exit(fn ->
          File.rm_rf!(tree)
          purge_baseline!(instance, pool, athanor.id, user_id)
        end)

        athanor = fill!(opts[:mode], ctx, athanor, opts[:mark_provisioned])

        for {ref, secrets} <- opts[:bind_keys] do
          Sanctum.Test.ConsentFixtures.bind_key!(ctx, ref, secrets)
        end

        if is_function(opts[:after_build], 1) do
          opts[:after_build].(ctx)
        end

        drain_build_supervisors!()

        File.cp_r!(tree, template_tree)
        File.rm_rf!(tree)
        clear_caches!(ctx)
        {ctx, user, athanor, tree}
      after
        :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :manual)
      end

    %__MODULE__{
      ctx: ctx,
      user: user,
      athanor: athanor,
      tree: tree,
      template_tree: template_tree,
      seed: seed
    }
  end

  @doc """
  Materialize a fresh per-test copy of `fixture`'s storage tree and register
  its removal and cache sweep before returning `fixture.ctx`.

  Call from each test's `setup` after `Cyfr.Test.Sandbox.setup!/1`.
  """
  @spec checkout!(t()) :: Sanctum.Context.t()
  def checkout!(%__MODULE__{ctx: ctx, tree: tree, template_tree: template_tree}) do
    if File.exists?(tree) do
      raise "#{ctx.athanor_id}'s tree is left from an earlier test"
    end

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf!(tree)
      clear_caches!(ctx)
    end)

    File.cp_r!(template_tree, tree)
    clear_caches!(ctx)

    # Registered after the tree removal so background work stops before the
    # copy is deleted.
    Cyfr.Test.Sandbox.stop_work_on_exit()
    ctx
  end

  @doc false
  @spec purge_baseline!(Prima.Instance.t(), pid(), String.t(), String.t()) :: :ok
  def purge_baseline!(instance, pool, athanor_id, user_id) do
    Arca.Instance.bind(instance, fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
        {:ok, :ok} =
          Arca.Repo.locking_transaction(fn ->
            for table <- @baseline_athanor_tables do
              Arca.Repo.delete_all(from(r in table, where: r.athanor_id == ^athanor_id))
            end

            Arca.Repo.delete_all(from(r in "athanors", where: r.id == ^athanor_id))
            Arca.Repo.delete_all(from(r in "person_identities", where: r.user_id == ^user_id))
            Arca.Repo.delete_all(from(r in "users", where: r.id == ^user_id))
            :ok
          end)
      end)
    end)

    :ok
  end

  defp build_person!(:local, _claim_namespace) do
    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    athanor = Sanctum.Test.People.athanor!(user)
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    {ctx, user, athanor, user.id}
  end

  defp build_person!(:prism, claim_namespace) do
    user = PrismWeb.ConnCase.test_user()
    if claim_namespace, do: PrismWeb.ConnCase.record_namespace!(user)
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: athanor.id}
    {ctx, user, athanor, user.user_id}
  end

  defp build_person!(:loop, _claim_namespace) do
    n = System.unique_integer([:positive])

    {:ok, person} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|loop#{n}",
        provider: "github",
        email: "loop#{n}@example.com",
        verified: true,
        name: "Loop"
      })

    athanor = Sanctum.Test.People.athanor!(person)
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: person.id, athanor_id: athanor.id}
    {ctx, person, athanor, person.id}
  end

  defp fill!(:provision, ctx, athanor, _mark_provisioned) do
    {:ok, %{provisioned_at: %DateTime{}} = filled} =
      Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)

    filled
  end

  defp fill!(:ready, ctx, athanor, mark_provisioned) do
    athanor =
      if mark_provisioned do
        {:ok, marked} = Sanctum.TestContext.mark_provisioned(athanor)
        marked
      else
        athanor
      end

    :ok = Sanctum.TestContext.shipped!(athanor.id)

    :ok =
      Arca.Overlay.pull_shipped(
        Sanctum.Context.actor(ctx),
        Compendium.AquaPath.soul_file()
      )

    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Compendium.AgentIndex.sync(ctx)
    {:ok, %{minted: minted}} = Sanctum.Consent.Bootstrap.run(ctx)

    soul = Prima.AgentRef.soul_ref()

    unless soul in minted do
      raise "expected baseline bootstrap to mint #{soul}, got #{inspect(minted)}"
    end

    {:ok, _} = Opus.authority_for(ctx, :default, soul)
    athanor
  end

  defp athanor_tree(ctx) do
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
  end

  defp clear_caches!(%{instance: %{id: id}, athanor_id: athanor_id} = ctx) do
    for pattern <- [
          {id, {:_, athanor_id}},
          {id, {:_, athanor_id, :_}},
          {id, {:_, :_, athanor_id}},
          {id, {:_, athanor_id, :_, :_}},
          {id, {:_, athanor_id, :_, :_, :_}}
        ] do
      Arca.Cache.delete_match(pattern)
    end

    Compendium.Registry.invalidate_executor_caches(ctx)
    Emissary.External.Proxy.invalidate_external_tools_cache(ctx)
    PrismWeb.ModelCatalog.forget(ctx.instance, athanor_id)

    Prima.Test.Slots.clear_unreaped(
      Opus.Slots,
      Opus.Attempt.slot_key(ctx.instance, athanor_id)
    )

    :ok
  end

  defp await_writers!(instance, pool) do
    Arca.Instance.bind(instance, fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
        {:ok, :ok} = Arca.Repo.locking_transaction(fn -> :ok end)
      end)
    end)

    :ok
  end

  defp drain_build_supervisors! do
    for name <- @build_supervisors, sup = Cyfr.Test.Sandbox.whereis(name), is_pid(sup) do
      for {_id, pid, _type, _mods} <- DynamicSupervisor.which_children(sup), is_pid(pid) do
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
        after
          5_000 ->
            Process.demonitor(ref, [:flush])
            DynamicSupervisor.terminate_child(sup, pid)
        end
      end
    end

    :ok
  end

  defp temp_dir(prefix) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    Path.join(System.tmp_dir!(), "#{prefix}_#{System.unique_integer([:positive])}_#{suffix}")
  end
end
