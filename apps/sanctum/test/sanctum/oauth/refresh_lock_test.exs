# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.OAuth.RefreshLockTest do
  @moduledoc """
  The refresh single flight across the CYFR: the `oauth_refresh` claim is
  what stops two members POSTing the same refresh token at once, and it is
  given up as soon as the refresh returns rather than held for its lease.

  What the claim cannot do — keep an old refresh from replacing a newer
  binding — is the binding ciphertext's compare-and-set, and is covered
  where that write lives (`Sanctum.VaultOAuthRefreshTest`).

  `job_claims` is shared, cross-node, node-global state. Each case takes a
  credential id of its own, so the key it writes is one nothing else
  touches.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Arca.JobClaims
  alias Sanctum.OAuth.RefreshLock

  @kind "oauth_refresh"
  @crashed "planted-refresh-argument-2b6f"

  defmodule Probe do
    @moduledoc false
    def refresh(:never), do: :ok
  end

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    n = System.unique_integer([:positive])
    athanor_id = "ath_refresh_#{n}"
    credential_id = "vlt_refresh_#{n}"

    {:ok,
     key: {:vault_oauth_refresh, athanor_id, credential_id},
     claim_key: "#{athanor_id}:#{credential_id}"}
  end

  test "the leader claims the CYFR's row and gives it up as soon as the refresh returns", %{
    key: key,
    claim_key: claim_key
  } do
    assert {:ok, "fresh"} =
             RefreshLock.run(instance(), key, fn -> {:ok, "fresh"} end, fn -> :stale end)

    assert {:ok, row} = JobClaims.read(instance(), @kind, claim_key)
    assert row.owner == activation()

    refute JobClaims.live?(instance(), row),
           "a one-shot claim held past its refresh makes the next member wait out a lease"
  end

  test "a refresh that raises still gives the claim up", %{key: key, claim_key: claim_key} do
    log =
      capture_log(fn ->
        assert {:error, {:authorization_required, _}} =
                 RefreshLock.run(
                   instance(),
                   key,
                   fn -> raise "provider exploded" end,
                   fn -> :stale end
                 )
      end)

    assert log =~ "refresh exited"

    assert {:ok, row} = JobClaims.read(instance(), @kind, claim_key)
    refute JobClaims.live?(instance(), row)
  end

  # A refresh that fails a function clause exits with the raw reason, its
  # failing frame holding the arguments, under no key the sanitizer knows.
  test "a refresh that fails a function clause logs its frame by arity, never its arguments",
       %{key: key} do
    log =
      capture_log(fn ->
        assert {:error, {:authorization_required, _}} =
                 RefreshLock.run(
                   instance(),
                   key,
                   fn -> apply(Probe, :refresh, [%{label: @crashed}]) end,
                   fn -> :stale end
                 )
      end)

    refute log =~ @crashed

    assert log =~
             "refresh exited: {:function_clause, [{Sanctum.OAuth.RefreshLockTest.Probe, :refresh, 1,"
  end

  test "a live peer's claim is read out, not raced: no provider call happens here", %{
    key: key,
    claim_key: claim_key
  } do
    {:ok, peer} = JobClaims.claim(instance(), @kind, claim_key, "member-b", 30_000)
    posted = :counters.new(1, [:atomics])

    refresh = fn ->
      :counters.add(posted, 1, 1)
      {:ok, "ours"}
    end

    assert {:ok, "the peer's"} =
             RefreshLock.run(instance(), key, refresh, fn -> {:ok, "the peer's"} end)

    assert :counters.get(posted, 1) == 0,
           "this member POSTed beside the member that held the CYFR's claim"

    # The peer's claim is untouched: a live claim is never taken.
    assert {:ok, still_held} = JobClaims.read(instance(), @kind, claim_key)
    assert still_held.owner == "member-b"
    assert still_held.fence == peer.fence
  end

  test "a peer that gives the claim up without a fresh bundle hands leadership on", %{
    key: key,
    claim_key: claim_key
  } do
    {:ok, peer} = JobClaims.claim(instance(), @kind, claim_key, "member-b", 30_000)
    posted = :counters.new(1, [:atomics])
    rechecks = :counters.new(1, [:atomics])

    # The peer finishes — and leaves nothing fresh behind, which is what a
    # leader that crashed mid-refresh looks like from here.
    recheck = fn ->
      :counters.add(rechecks, 1, 1)
      if :counters.get(rechecks, 1) >= 2, do: JobClaims.release(instance(), peer)
      :stale
    end

    refresh = fn ->
      :counters.add(posted, 1, 1)
      {:ok, "ours"}
    end

    assert {:ok, "ours"} = RefreshLock.run(instance(), key, refresh, recheck)
    assert :counters.get(posted, 1) == 1

    assert {:ok, row} = JobClaims.read(instance(), @kind, claim_key)
    assert row.owner == activation()
    refute JobClaims.live?(instance(), row)
  end

  test "a wait on a peer that never finishes ends at its bound", %{
    key: key,
    claim_key: claim_key
  } do
    {:ok, _peer} = JobClaims.claim(instance(), @kind, claim_key, "member-b", 30_000)
    posted = :counters.new(1, [:atomics])

    refresh = fn ->
      :counters.add(posted, 1, 1)
      {:ok, "ours"}
    end

    assert {:error, {:authorization_required, detail}} =
             RefreshLock.run(instance(), key, refresh, fn -> :stale end, 400)

    assert detail =~ "concurrent token refresh"
    assert :counters.get(posted, 1) == 0
  end

  # An opening that waits for the file: another BEAM holds its lease,
  # live, and this one has taken nothing yet. It does not act, so it
  # refreshes nothing and takes no claim, whatever the key. The opening's
  # control plane is put in a claimant's state, nothing recorded, its
  # cached state's restore registered before it changes.
  test "an opening waiting for the file's lease runs no refresh and claims nothing", %{
    key: key,
    claim_key: claim_key
  } do
    instance = instance()
    saved = Arca.ControlPlane.cached_state(instance)
    on_exit(fn -> Arca.ControlPlane.restore_cached_state(instance, saved) end)
    :ok = Arca.ControlPlane.reset(instance)

    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    assert Arca.Instance.open?(instance)
    test = self()

    assert {:error, :database_error} =
             RefreshLock.run(instance, key, fn -> send(test, :refreshed) end, fn -> :stale end)

    refute_received :refreshed
    assert {:error, :not_found} = JobClaims.read(instance, @kind, claim_key)
  end

  # The open activation: the lease's owner every claimant names.
  defp activation do
    {:ok, activation} = Arca.ControlPlane.owner(instance())
    activation
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
end
