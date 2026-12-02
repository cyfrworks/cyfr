# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Tenancy.AthanorCensusTest do
  @moduledoc """
  Writes racing for the server's last athanor places (`CYFR_MAX_ATHANORS`),
  on connections of their own: inside the sandbox one shared connection
  would serialize them. Every write that can raise the number of active
  athanors counts it under the census lock (`Arca.AthanorCensus`), in the
  transaction that writes.

  The racers run as concurrent processes; SQLite's one write lock admits
  one transaction at a time, so each counts what the ones before it
  wrote.

  The cap is a stored setting, and a row written in a test's sandbox
  transaction is invisible to the racers' own connections, so it is
  written outside the sandbox, with the node's cached value dropped so the
  racers read it. Every person a case makes carries the case's run number
  in their address, and the setting, the people and every row of theirs
  are deleted outside the sandbox when the case ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.PlatformSettings, as: Store
  alias Arca.Schemas.{Athanor, User}
  alias Ecto.Adapters.SQL.Sandbox
  alias Sanctum.Tenancy.{Athanors, Users}

  @key "max_athanors"
  @racers 8

  setup do
    run = System.unique_integer([:positive])

    # The case owns the setting's row outright: it stores one and deletes
    # it, so there must be none to restore.
    unboxed(fn -> {:error, :not_found} = Store.get(instance(), @key) end)

    on_exit(fn ->
      unboxed(fn ->
        with {:ok, _} <- Store.get(instance(), @key) do
          {:ok, %{revision: revision}} = Store.all(instance())
          {:ok, _} = Store.delete(instance(), @key, revision)
        end

        cleanup!(run)
      end)

      Store.invalidate(instance(), @key)
    end)

    {:ok, run: run}
  end

  test "the census lock is refused outside a transaction" do
    assert_raise RuntimeError, ~r/outside a transaction/, fn ->
      unboxed(&Arca.AthanorCensus.lock/0)
    end

    assert {:ok, :ok} = unboxed(fn -> Arca.Repo.transaction(&Arca.AthanorCensus.lock/0) end)
  end

  test "personal mints at the server's last two places: two land, and a refusal leaves no row",
       %{run: run} do
    owners = for i <- 1..@racers, do: person!(run, i)
    cap = cap!(2)

    answers =
      race(
        Enum.map(owners, fn owner -> fn -> Athanors.create(instance(), personal(owner)) end end)
      )

    assert Enum.count(answers, &match?({:ok, _}, &1)) == 2
    assert Enum.count(answers, &(&1 == refused(cap))) == @racers - 2
    assert active() == cap

    for {owner, answer} <- Enum.zip(owners, answers), answer == refused(cap) do
      assert {:error, :not_found} = unboxed(fn -> Athanors.get_by_owner(instance(), owner.id) end)
    end
  end

  test "personal admissions at the server's last two places: each counts before it writes, two land",
       %{run: run} do
    owners = for i <- 1..@racers, do: person!(run, i)
    cap = cap!(2)

    answers = race(Enum.map(owners, fn owner -> fn -> admitted(owner) end end))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == 2
    assert Enum.count(answers, &(&1 == refused(cap))) == @racers - 2
    assert active() == cap

    for {owner, answer} <- Enum.zip(owners, answers), answer == refused(cap) do
      assert {:error, :not_found} = unboxed(fn -> Athanors.get_by_owner(instance(), owner.id) end)
    end
  end

  test "two allows at the server's last place: one lands, the other stays denied",
       %{run: run} do
    denied = for i <- 1..2, do: denied_owner!(run, i)
    cap = cap!(1)

    answers =
      race(Enum.map(denied, fn {user, _own} -> fn -> Users.allow(instance(), user) end end))

    assert Enum.count(answers, &match?({:ok, _}, &1)) == 1
    assert Enum.count(answers, &(&1 == refused(cap))) == 1
    assert active() == cap

    for {{user, own}, answer} <- Enum.zip(denied, answers), answer == refused(cap) do
      assert {:ok, %{status: "denied"}} = unboxed(fn -> Users.get(instance(), user.id) end)
      assert {:ok, %{status: "archived"}} = unboxed(fn -> Athanors.get(instance(), own.id) end)
    end
  end

  test "an allow and a mint at the server's last place: one lands", %{run: run} do
    {user, _own} = denied_owner!(run, 1)
    owner = person!(run, 2)
    cap = cap!(1)

    answers =
      race([
        fn -> Users.allow(instance(), user) end,
        fn -> Athanors.create(instance(), personal(owner)) end
      ])

    assert Enum.count(answers, &match?({:ok, _}, &1)) == 1
    assert Enum.count(answers, &(&1 == refused(cap))) == 1
    assert active() == cap
  end

  # ---- the race ----------------------------------------------------------------

  # Run each call on a connection of its own and answer what each answered,
  # in order.
  defp race(calls) do
    calls |> Enum.map(&racer/1) |> Enum.map(&Task.await(&1, 30_000))
  end

  defp racer(call), do: Task.async(fn -> unboxed(call) end)

  # ---- fixtures ----------------------------------------------------------------

  # Store the cap as the active count now plus `places`, outside the
  # sandbox, and drop the node's cached value so the racers read it.
  defp cap!(places) do
    cap = active() + places

    unboxed(fn ->
      {:ok, %{revision: revision}} = Store.all(instance())
      {:ok, _} = Store.put(instance(), @key, cap, revision, "test")
    end)

    Store.invalidate(instance(), @key)
    cap
  end

  defp refused(cap), do: {:error, {:limit_reached, :max_athanors, cap}}

  defp active do
    {:ok, count} = unboxed(fn -> Athanors.count(instance()) end)
    count
  end

  # A real person row, so a mint that holds them holds a row: the row
  # alone, with no athanor yet, so the case's own mints are the only
  # athanors they hold.
  defp person!(run, i) do
    now = DateTime.utc_now()

    {:ok, %{id: user_id}} =
      unboxed(fn ->
        Arca.Test.People.mint(
          Prima.Actor.system(instance()),
          %{
            id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
            email: "census#{run}-#{i}@example.com",
            email_verified: true,
            first_seen_at: now,
            last_seen_at: now,
            created_at: now,
            updated_at: now
          }
        )
      end)

    {:ok, user} = unboxed(fn -> Users.get(instance(), user_id) end)
    user
  end

  defp personal(owner) do
    %{
      name: "Census #{owner.id}",
      slug: "census-" <> String.downcase(String.replace(owner.id, ~r/[^a-zA-Z0-9]/, "")),
      owner_user_id: owner.id,
      created_by: owner.id
    }
  end

  # An admission's shape (`Sanctum.Newcomer`): the place counted under the
  # census lock before anything is written, and the person's athanor
  # minted later in the same transaction with no cap of its own.
  defp admitted(owner) do
    attrs = personal(owner)

    Arca.Repo.transaction(fn ->
      with :ok <- Athanors.personal_place(instance()),
           {:ok, athanor} <-
             Athanors.create_personal(instance(), Map.delete(attrs, :slug), [attrs.slug]) do
        athanor
      else
        {:error, reason} -> Arca.Repo.rollback(reason)
      end
    end)
  end

  # A person with their own athanor, as sign-in leaves them, then denied,
  # which archives the athanor.
  defp denied_owner!(run, i) do
    user = person!(run, i)

    unboxed(fn ->
      {:ok, own} = Athanors.create(instance(), personal(user))
      {:ok, denied} = Users.deny(instance(), user)
      {denied, own}
    end)
  end

  defp cleanup!(run) do
    users =
      Arca.Repo.all(from(u in User, where: like(u.email, ^"census#{run}-%"), select: u.id))

    athanors =
      Arca.Repo.all(
        from(a in Athanor,
          where: a.created_by in ^users or a.owner_user_id in ^users,
          select: a.id
        )
      )

    Arca.Repo.delete_all(from(u in User, where: u.id in ^users))
    Arca.Repo.delete_all(from(a in Athanor, where: a.id in ^athanors))
  end

  # Outside the sandbox, on a connection of the suite's CYFR's own pool:
  # this case's process is entered into no CYFR, so the call is bound.
  defp unboxed(fun) do
    instance = instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
end
