# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AthanorFixture do
  @moduledoc """
  One provisioned or ready athanor per synchronous test module, checked out
  per test with its own fresh copy of the storage tree.

  `prepare!/1` runs once from `setup_all`. It lays the seed bundle, commits
  the person, athanor, shipped units, index rows and bound keys into the
  suite database outside the sandbox, snapshots the athanor's disk tree to
  a read-only template folder and removes the live tree. Its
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

  @doc """
  Build and snapshot one baseline athanor for the calling module's `setup_all`.

  Options:

    * `:reagents` names shipped reagents passed to `Cyfr.Test.SeedBundle.lay!/1`
      (default `~w(openai files http)`).
    * `:seed_members` holds `{name, opts}` tuples laid via
      `Cyfr.Test.SeedBundle.member!/3` before filling (default `[]`).
    * `:mode` is `:provision` (`Sanctum.Provisioning.provision/3` and
      `Aqua.Files.Seed.ensure/1`, default) or `:ready` (`shipped!`,
      `AutoIndexer.scan` and `Aqua.Files.Index.sync`).
    * `:person` is `:local` (`Sanctum.TestContext.person!/1`, default),
      `:prism` (`PrismWeb.ConnCase.test_user/0`), or `:loop` (the linked
      GitHub person `Aqua.LoopTest` uses).
    * `:mark_provisioned` marks the athanor provisioned in `:ready` mode
      before filling (default `false`).
    * `:claim_namespace` records the user's claimed namespace with `:prism`
      (default `false`).
    * `:bind_keys` lists `{reagent_ref, secrets}` pairs entered via
      `Sanctum.TestContext.key!/3` (default enters openai's).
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

    {:ok, cleanup} = Agent.start(fn -> %{user_id: nil, athanor_id: nil, tree: nil} end)
    register_purge_on_exit!(cleanup, instance, pool)
    track = fn updates -> Agent.update(cleanup, &Map.merge(&1, updates)) end

    {ctx, user, athanor, tree} =
      try do
        :ok = Ecto.Adapters.SQL.Sandbox.mode(pool, :auto)

        {ctx, user, athanor, _user_id} =
          build_person!(opts[:person], opts[:claim_namespace], track)

        tree = athanor_tree(ctx)

        if File.exists?(tree) do
          raise "#{ctx.athanor_id}'s tree is left from another test"
        end

        track.(%{tree: tree})

        athanor = fill!(opts[:mode], ctx, athanor, opts[:mark_provisioned])

        for {ref, secrets} <- opts[:bind_keys] do
          Sanctum.TestContext.key!(ctx, ref, secrets)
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
        drain_build_supervisors!()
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
  @spec purge_baseline!(Prima.Instance.t(), pid(), String.t() | nil, String.t() | nil) :: :ok
  def purge_baseline!(instance, pool, athanor_id, user_id) do
    Arca.Instance.bind(instance, fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
        {:ok, :ok} =
          Arca.Repo.locking_transaction(fn ->
            athanor_ids = collect_athanor_ids(athanor_id, user_id)

            for id <- athanor_ids do
              {:ok, _} =
                Arca.Test.TenantTables.delete_all_for(Prima.Actor.in_athanor(instance, id))
            end

            if athanor_ids != [] do
              Arca.Repo.delete_all(from(r in "athanors", where: r.id in ^athanor_ids))
            end

            if user_id do
              identifiers =
                Arca.Repo.all(
                  from(r in "person_identities",
                    where: r.user_id == ^user_id,
                    select: r.identifier
                  )
                )

              Arca.Repo.delete_all(from(r in "person_identities", where: r.user_id == ^user_id))

              if identifiers != [] do
                Arca.Repo.delete_all(
                  from(r in "directory_heads", where: r.identifier in ^identifiers)
                )

                # The allow the person's account was admitted by.
                Arca.Repo.delete_all(
                  from(r in "server_allowlist", where: r.value in ^identifiers)
                )
              end

              Arca.Repo.delete_all(from(r in "users", where: r.id == ^user_id))
            end

            :ok
          end)
      end)
    end)

    :ok
  end

  defp register_purge_on_exit!(cleanup, instance, pool) do
    ExUnit.Callbacks.on_exit(fn ->
      %{user_id: user_id, athanor_id: athanor_id, tree: tree} =
        try do
          Agent.get(cleanup, & &1)
        after
          if Process.alive?(cleanup), do: Agent.stop(cleanup)
        end

      if tree, do: File.rm_rf!(tree)

      if athanor_id || user_id do
        purge_baseline!(instance, pool, athanor_id, user_id)
      end
    end)
  rescue
    error ->
      if Process.alive?(cleanup), do: Agent.stop(cleanup)
      reraise error, __STACKTRACE__
  end

  defp collect_athanor_ids(athanor_id, user_id) do
    owned =
      if user_id do
        Arca.Repo.all(from(a in "athanors", where: a.owner_user_id == ^user_id, select: a.id))
      else
        []
      end

    [athanor_id | owned]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp build_person!(:local, _claim_namespace, track) do
    {ctx, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:prism))
    track.(%{user_id: user.id})
    athanor = Sanctum.Test.People.athanor!(user)
    track.(%{athanor_id: athanor.id})
    ctx = %{ctx | athanor_id: athanor.id, origin: :interactive}
    {ctx, user, athanor, user.id}
  end

  defp build_person!(:prism, claim_namespace, track) do
    user = PrismWeb.ConnCase.test_user()
    track.(%{user_id: user.user_id})
    if claim_namespace, do: PrismWeb.ConnCase.record_namespace!(user)
    athanor = Sanctum.Test.People.athanor!(user.user_id)
    track.(%{athanor_id: athanor.id})
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: user.user_id, athanor_id: athanor.id}
    {ctx, user, athanor, user.user_id}
  end

  defp build_person!(:loop, _claim_namespace, track) do
    n = System.unique_integer([:positive])

    {:ok, person} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|loop#{n}",
        provider: "github",
        email: "loop#{n}@example.com",
        verified: true,
        name: "Loop"
      })

    track.(%{user_id: person.id})
    athanor = Sanctum.Test.People.athanor!(person)
    track.(%{athanor_id: athanor.id})
    ctx = %{Sanctum.TestContext.local(:prism) | user_id: person.id, athanor_id: athanor.id}
    {ctx, person, athanor, person.id}
  end

  # The entries' fill, then Aqua's own seed, as the athanor's first read
  # of its agents makes it (`Aqua.Files.Seed.ensure/1`).
  defp fill!(:provision, ctx, athanor, _mark_provisioned) do
    {:ok, %{provisioned_at: %DateTime{}} = filled} =
      Sanctum.Provisioning.provision(ctx.instance, athanor, ctx)

    :ok = Aqua.Files.Seed.ensure(ctx)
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
        Aqua.Files.Path.soul_file()
      )

    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    athanor
  end

  defp athanor_tree(ctx) do
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
  end

  # Relies on the suite's zero cache lifetime for per-person caches.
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
    Opus.ToolServers.Proxy.invalidate_external_tools_cache(ctx)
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
