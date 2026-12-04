# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.AthanorFixtureTest do
  @moduledoc """
  Per-file baseline athanor isolation. Writes to disk, database rows and
  per-athanor ETS caches made inside one test never reach the next test, and
  purging a baseline leaves no committed rows or storage folders behind.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.AthanorFixture

  setup_all do
    fixture = AthanorFixture.prepare!()
    soul_path = Compendium.AquaPath.soul_file()
    {:ok, fixture: fixture, soul_path: soul_path}
  end

  setup %{fixture: fixture} do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()
    ctx = AthanorFixture.checkout!(fixture)
    {:ok, ctx: ctx, fixture: fixture}
  end

  # Both tests assert clean baseline state and then dirty disk, database and
  # ETS cache for the shared athanor_id. Regardless of ExUnit's seed order,
  # the second test to run fails immediately if the per-test copy is skipped,
  # shared with the template, or not rolled back.
  for label <- [:first, :second] do
    test "disk, database and cache writes in #{label} do not reach another test", %{
      ctx: ctx,
      fixture: fixture,
      soul_path: soul_path
    } do
      actor = Sanctum.Context.actor(ctx)
      stray_disk = Path.join(fixture.tree, "stray-from-other-test.txt")
      refute File.exists?(stray_disk)

      {:ok, soul_bytes} = Arca.get(actor, soul_path)
      refute soul_bytes =~ "mutated-by-other-test"

      assert {:error, :not_found} = Arca.get(actor, ["notes", "leaked.md"])
      assert {:ok, agents} = Arca.AgentStorage.list(actor)
      refute Enum.any?(agents, &(&1.name == "leaked-member"))
      assert Arca.ThreadStorage.list(actor) == []
      assert Arca.Cache.get(Arca.Cache.Keys.external_tools(actor)) == :miss

      caps_key =
        {ctx.instance.id, {:model_caps, ctx.athanor_id, "r:local.openai:1.0.0", "m", nil}}

      assert Arca.Cache.get(caps_key) == :miss

      # Mutate disk directly (adding a stray file and overwriting the committed
      # soul file in place via Arca.put, which SQL rollback alone cannot undo),
      # write DB rows and poison per-athanor ETS caches.
      File.write!(stray_disk, "leaked")
      :ok = Arca.put(actor, soul_path, soul_bytes <> "\nmutated-by-other-test\n")

      :ok = Arca.put(actor, ["notes", "leaked.md"], "from #{unquote(label)}")

      :ok =
        Arca.put(
          actor,
          Compendium.AquaPath.crew_file("leaked-member"),
          "---\ntitle: Leaked\ndescription: Temporary.\nbrain_ref: r:local.openai\n" <>
            "model: claude-sonnet-5-5\n---\n"
        )

      {:ok, _} = Compendium.AgentIndex.sync(ctx)
      {:ok, _} = Arca.Test.Days.thread(actor)

      epoch = Arca.Cache.Epoch.current(Arca.Cache.Keys.external_tools_epoch(actor))
      :ok = Arca.Cache.Epoch.put(Arca.Cache.Keys.external_tools(actor), epoch, [:poison], 60_000)
      :ok = Arca.Cache.put(caps_key, %{poisoned: true}, 60_000)

      assert File.exists?(stray_disk)
      assert {:ok, mutated} = Arca.get(actor, soul_path)
      assert mutated =~ "mutated-by-other-test"
      assert {:ok, agents_after} = Arca.AgentStorage.list(actor)
      assert Enum.any?(agents_after, &(&1.name == "leaked-member"))
      assert [_] = Arca.ThreadStorage.list(actor)
      assert {:ok, [:poison]} = Arca.Cache.Epoch.get(Arca.Cache.Keys.external_tools(actor), epoch)
      assert {:ok, %{poisoned: true}} = Arca.Cache.get(caps_key)
    end
  end
end

defmodule Cyfr.Test.AthanorFixturePurgeTest do
  @moduledoc false

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.AthanorFixture

  test "purge_baseline! removes every committed row for the baseline athanor and user" do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    :ok = Arca.Instance.enter(instance)

    fixture = AthanorFixture.prepare!(mode: :ready, person: :prism, mark_provisioned: true)
    athanor_id = fixture.athanor.id
    user_id = fixture.user.user_id

    Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
      assert Arca.Repo.aggregate(from(r in "athanors", where: r.id == ^athanor_id), :count) == 1
      assert Arca.Repo.aggregate(from(r in "users", where: r.id == ^user_id), :count) == 1

      assert Arca.Repo.aggregate(from(r in "entries", where: r.athanor_id == ^athanor_id), :count) >
               0

      assert Arca.Repo.aggregate(
               from(r in "consents", where: r.athanor_id == ^athanor_id),
               :count
             ) > 0

      assert Arca.Repo.aggregate(
               from(r in "storage_units", where: r.athanor_id == ^athanor_id),
               :count
             ) > 0
    end)

    :ok = AthanorFixture.purge_baseline!(instance, pool, athanor_id, user_id)

    Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
      assert Arca.Repo.aggregate(from(r in "athanors", where: r.id == ^athanor_id), :count) == 0
      assert Arca.Repo.aggregate(from(r in "users", where: r.id == ^user_id), :count) == 0

      for table <-
            ~w(entries agents consents profiles vault_entries storage_units storage_commits) do
        assert Arca.Repo.aggregate(from(r in table, where: r.athanor_id == ^athanor_id), :count) ==
                 0,
               "leftover rows in #{table}"
      end
    end)
  end
end
