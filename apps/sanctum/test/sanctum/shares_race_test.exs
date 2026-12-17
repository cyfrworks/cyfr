# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SharesRaceTest do
  @moduledoc """
  A use of a share racing a narrowing of its audience, each on a
  connection of its own: inside the sandbox one shared connection would
  serialize what the case is about. A narrowing takes no lock of its own,
  so the use's claim, which reads the share's row under its lock, holds it
  to the audience the resolution admitted the person under. The claim
  waits for the holder's write lock. Every row the case writes is removed
  when it ends.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Arca.Test.Shares, as: Fixture
  alias Arca.Test.SuiteBoot
  alias Ecto.Adapters.SQL.Sandbox

  @inside %{uri: URI.parse("https://api.example.com/v1/quotes"), method: "GET"}

  setup do
    {:ok, made} = Agent.start(fn -> [] end)

    on_exit(fn ->
      unboxed(fn -> purge!(Agent.get(made, & &1)) end)
      Agent.stop(made)
    end)

    {:ok, made: made}
  end

  # A connection of its own on the suite's CYFR's pool, the calling process
  # bound to that CYFR for its length: neither the case nor its tasks are
  # entered into it.
  defp unboxed(fun) do
    instance = SuiteBoot.instance()
    {:ok, pool} = Arca.Instance.pool(instance)
    Arca.Instance.bind(instance, fn -> Sandbox.unboxed_run(pool, fun) end)
  end

  # A person and their own athanor, in this CYFR as an admission leaves
  # them (their account's allow), recorded for the purge.
  defp owned!(made) do
    owner =
      unboxed(fn ->
        owner = Fixture.owner!()
        Arca.Test.People.admit!(owner.user.id)
        owner
      end)

    :ok = Agent.update(made, &[owner | &1])
    owner
  end

  # A shared thread `creator` made, recorded for the purge.
  defp thread!(made, creator) do
    {:ok, thread} =
      unboxed(fn ->
        Arca.SharedThreads.create(Prima.Actor.system(SuiteBoot.instance()), %{
          title: "Desk",
          created_by: creator
        })
      end)

    :ok = Agent.update(made, &[%{thread: thread} | &1])
    thread
  end

  # The threads go first: their seats name the people purged after them.
  defp purge!(made) do
    {threads, owners} = Enum.split_with(made, &Map.has_key?(&1, :thread))

    for %{thread: thread} <- threads,
        do: Arca.Repo.delete_all(from(t in Arca.Schemas.Thread, where: t.id == ^thread.id))

    for %{athanor: athanor, user: user} <- owners do
      {:ok, _} =
        Arca.Test.TenantTables.delete_all_for(
          Prima.Actor.in_athanor(SuiteBoot.instance(), athanor.id)
        )

      Arca.Repo.delete_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor.id))

      if user do
        :ok = Arca.Test.People.forget!([user.id])
        Arca.Repo.delete_all(from(u in Arca.Schemas.User, where: u.id == ^user.id))
      end
    end
  end

  # The person signed in to their own athanor.
  defp context(%{user: user, athanor: athanor}) do
    %{Sanctum.TestContext.local() | user_id: user.id, athanor_id: athanor.id}
  end

  test "a narrowing that lands while a use waits on the share's row refuses the use: not " <>
         "offered, with nothing counted or unsealed",
       %{made: made} do
    terry = owned!(made)
    alice = owned!(made)
    thread = thread!(made, terry.user.id)
    entry = unboxed(fn -> Fixture.entry!(terry.actor, %{field_names: ~s(["KEY"])}) end)
    share = unboxed(fn -> Fixture.share!(terry.actor, entry.id) end)

    parent = self()

    # The holder takes the share's row as a revoke would, waits while the
    # use stands unanswered behind its write lock, then narrows the share
    # to a thread Alice is not in, and commits.
    holder =
      Task.async(fn ->
        unboxed(fn ->
          Arca.Repo.locking_transaction(fn ->
            from(s in Arca.Schemas.Share, where: s.id == ^share.id, select: s.id)
            |> Arca.Repo.one!()

            send(parent, {:held, self()})

            receive do
              :narrow ->
                Arca.Shares.set_audience(
                  terry.actor,
                  share.id,
                  %{audience: "everyone", thread_id: nil},
                  %{audience: "thread", thread_id: thread.id}
                )
            end
          end)
        end)
      end)

    assert_receive {:held, holding}, 10_000

    use =
      Task.async(fn ->
        unboxed(fn ->
          Sanctum.Shares.attach_value(
            context(alice),
            share.id,
            alice.user.id,
            @inside,
            {"KEY", %{provider: "example.com", fields: ["KEY"], scopes: [], attach: nil}}
          )
        end)
      end)

    assert Task.yield(use, 300) == nil

    send(holding, :narrow)
    assert {:ok, {:ok, %{audience: "thread"}}} = Task.await(holder, 15_000)
    assert Task.await(use, 15_000) == {:error, :not_offered}

    assert {:ok, %{people: [], totals: []}} =
             unboxed(fn -> Arca.ShareUsage.usage(terry.actor, share.id, 1) end)

    assert {:ok, %{last_used_at: nil}} =
             unboxed(fn -> Arca.VaultStorage.get(terry.actor, entry.id) end)
  end
end
