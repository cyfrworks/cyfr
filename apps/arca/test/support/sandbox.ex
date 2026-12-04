# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Test.Sandbox do
  @moduledoc """
  The database sandbox for one test.

  `start_owner!/1` starts a sandbox owner of its own — not the test
  process — so work the test leaves behind still has a connection while it
  is stopped, and stops it before the owner goes. A sync test runs in
  shared mode and alone; an async test shares the pool with its
  neighbours, so its own process is allowed explicitly and nothing is
  swept for it.

  The owner's rollback is also the end of every platform setting the test
  wrote, and the settings cache (`Arca.PlatformSettings`) is the opening's:
  a value read inside the test's transaction stays cached past it. So once
  the owner has stopped, every cached setting of that opening is aged, every time, and the
  next test's first read of each asks the store. Two limits: a reader
  still in flight when the owner stops can publish what it read after the
  aging, which is work outliving its test, stopped by the templates' sweep
  before this runs (`Cyfr.Test.Sandbox`); and aging keeps the value, so a
  `:serve` key still answers its last value to a next test whose store
  cannot answer.

  The owner's connection is the suite's opening's pool, addressed by what
  `Arca.Instance.pool/2` answers, and the test's process is entered to the
  suite's CYFR for the rest of its life (`Arca.Instance.enter/2`), so a
  test's own `Arca.Repo` calls reach the suite's file and no other; a call
  with an actor of another CYFR binds that CYFR for its length. `owner!/2`
  is an owner on any opening's pool, entering nothing: a test of two
  CYFRs takes one on each (`Cyfr.Test.Instances`).

  This is the owner protocol and nothing else. `Cyfr.Test.Sandbox` builds
  on it: the umbrella's suite also has to lend the connection to the
  dynamic supervisors the apps above start, and to stop the work running
  on them before the owner goes, which is knowledge Arca does not have.
  """

  @doc """
  Check a connection out for this test and register its release.

  `tags` is the test's own — `:async` decides whether the checkout is
  shared with every process or lent to this one. `:ownership_timeout`, when
  present, overrides the repo's timeout for this checkout alone; without
  it, a `:timeout` longer than the repo's ownership timeout owns the
  checkout for as long as the test may run.
  """
  @spec start_owner!(map()) :: pid()
  def start_owner!(tags \\ %{}) do
    instance = Arca.Test.SuiteBoot.instance()
    :ok = Arca.Instance.enter(instance)
    owner!(instance, tags)
  end

  @doc """
  A sandbox owner on `instance`'s main pool for the calling test, as
  `start_owner!/1` takes one, `tags` alike, with the calling process
  bound to nothing: its release is registered with the test's exit.
  """
  @spec owner!(Prima.Instance.t(), map()) :: pid()
  def owner!(%Prima.Instance{} = instance, tags \\ %{}) do
    {:ok, pool} = Arca.Instance.pool(instance)

    shared? = not Map.get(tags, :async, false)
    if shared?, do: await_writers(instance, pool)

    opts = tags |> ownership() |> Keyword.put(:shared, shared?)

    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(pool, opts)

    ExUnit.Callbacks.on_exit(fn ->
      :ok = stop_owner(pool, owner)
      Arca.PlatformSettings.invalidate(instance, :all)
    end)

    unless shared?, do: Ecto.Adapters.SQL.Sandbox.allow(pool, owner, self())
    owner
  end

  # The ownership the checkout asks for. The pool's own ends an owner at
  # the repo's ownership timeout whatever ExUnit allows the test, and the
  # test's next read is then refused (`DBConnection.OwnershipError`); a
  # named `:ownership_timeout` wins, shorter or longer.
  defp ownership(%{ownership_timeout: timeout}), do: [ownership_timeout: timeout]

  defp ownership(%{timeout: timeout}) when is_integer(timeout) do
    if timeout > Keyword.fetch!(Arca.Repo.config(), :ownership_timeout),
      do: [ownership_timeout: timeout],
      else: []
  end

  defp ownership(_tags), do: []

  # A sync test runs alone, but not on a quiet store: `stop_owner/2`
  # answers once the owner before it is gone, and the pool rolls that
  # owner's transaction back on its connection afterwards, as it does each
  # async test's when the async tests end. A transaction that has read
  # does not wait for a write lock another connection holds; its first
  # write answers busy at once. So a sync test starts once no other
  # connection holds the write lock, taken and given back on a connection
  # outside the sandbox, which waits for it as any writer does.
  defp await_writers(instance, pool) do
    Arca.Instance.bind(instance, fn ->
      Ecto.Adapters.SQL.Sandbox.unboxed_run(pool, fn ->
        {:ok, :ok} = Arca.Repo.locking_transaction(fn -> :ok end)
      end)
    end)

    :ok
  end

  @doc """
  Stop `owner`, a sandbox owner on `pool`, so that when this answers the
  pool names it no more: a process with no connection of its own is then
  told so (`DBConnection.OwnershipError`) and checks one out.

  A stop alone answers once the owner is gone, while its connection and
  the pool's manager learn of that afterwards, each from its own monitor:
  until the manager has, it still shares the owner's connection with any
  process that has none, and that connection's end exits the process. So
  the owner first checks its connection in, which the manager takes in
  the call, and stops only then. An owner on a pool that has closed with
  its opening (a test that closes it) has nothing to check in.
  """
  @spec stop_owner(pid(), pid()) :: :ok
  def stop_owner(pool, owner) do
    if Process.alive?(pool),
      do: Agent.get(owner, fn _state -> Ecto.Adapters.SQL.Sandbox.checkin(pool) end)

    Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
  end

  @doc "The owner, for a test that starts no work of its own."
  @spec setup!(map()) :: pid()
  def setup!(tags \\ %{}), do: start_owner!(tags)
end
