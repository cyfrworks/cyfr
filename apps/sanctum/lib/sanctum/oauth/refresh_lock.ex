# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.OAuth.RefreshLock do
  @moduledoc """
  CYFR-wide single-flight serializer for OAuth token refresh.

  The refresh race lives at the *provider*: two concurrent refreshes present
  the same refresh token, and a provider that rotates refresh tokens on use
  invalidates the loser's stored bundle — a compare-and-swap on our side
  cannot prevent that. Exactly one refresh per key may be in flight; every
  other caller waits for the leader and re-reads the result.

  ## Two locks, because they answer two different questions

    * **This BEAM's `Registry`**, keyed by the CYFR's id, serializes one
      CYFR's callers in this BEAM.
      Each call runs in a supervised task that tries to register the key.
      The winner (leader) goes on; a loser (follower) monitors the
      leader's task and, when it goes down, reports back so the caller can
      re-read the freshly stored token. The Registry entry dies with the
      leader's task, so a crashed refresh never leaves a stuck lock. It is
      also what makes the claim below meaningful: `Arca.JobClaims` admits
      one *owner*, and every caller in one opening shares its activation
      (`Arca.ControlPlane.owner/1`). The entry's value is the activation
      that registered it: a caller finding an ended opening's leader
      neither follows it nor reads its end as a refresh, and contends for
      the key again once that leader is gone.

    * **The `oauth_refresh` claim row** (`Arca.JobClaims`, key
      `"<athanor_id>:<credential_id>"`, a 30 s one-shot lease released as
      soon as the refresh returns) serializes the openings of the CYFR's
      file. An opening that finds another's live claim does not POST: it
      waits for that one, re-reading the stored bundle, and takes the
      claim itself only once the row is free again.

  ## What the claim does not do, and the compare-and-set that does

  The claim stops N openings refreshing at once. It cannot make a refresh
  that overran its 30 s lease harmless, because the provider call has
  already happened by then. The property — **an old refresh cannot
  replace a newer bundle** — is enforced by the write, not by the lock:
  `Sanctum.Vault.OAuth` seals its result and writes it through
  `Arca.VaultStorage.rotate_payload/4`, a compare-and-set on the
  `payload_rev` the refresher read inside the lock. A refresh whose write
  lands after a newer bundle (a rotate, a re-authorization) finds a
  revision it did not read, loses, and is reconciled against what actually
  stands. A binding change that writes no payload does not move that
  revision; `Sanctum.Vault.OAuth` checks the binding itself, at each
  re-read and again after the write, before a token is answered.

  That is also why a leader does not re-check its claim before writing
  back: by then the provider has rotated the refresh token this refresh
  consumed, so dropping the response would strand the entry on a dead
  token family. The CAS is the fence for that write, and it is a stricter
  one than the claim — it names the resource rather than the lock.

  Keys are `{kind, athanor_id, subject_id}` triples: the local registry
  takes the whole term beside the CYFR's id, and the claim row takes
  `"<athanor_id>:<subject_id>"`, which is what the CYFR's roster of
  singleton jobs names an OAuth refresh by.
  """

  require Logger

  alias Arca.JobClaims

  @registry Sanctum.OAuth.RefreshRegistry
  @task_supervisor Sanctum.OAuth.RefreshTaskSupervisor

  @kind "oauth_refresh"
  # One-shot: the lease is a ceiling on an opening that died holding it, not
  # a budget the refresh renews. Released as soon as the binding is written.
  @claim_lease_ms 30_000
  @peer_poll_ms 250

  @default_timeout_ms 20_000

  @doc """
  Run `refresh_fun` under the single-flight lock for `key`.

  `key` is `{kind, athanor_id, subject_id}`; the claim row the CYFR
  serializes on is `"<athanor_id>:<subject_id>"`.

  `recheck_fun` is invoked when another caller's refresh completed first; it
  must re-read the stored token and return `{:ok, token}` when fresh or
  `:stale` to trigger one bounded retry (covers a leader that crashed
  mid-refresh). It is also what an opening waiting on another's claim
  polls, so a refresh that landed there is read rather than repeated.
  """
  @spec run(
          Prima.Instance.t(),
          {atom(), String.t(), String.t()},
          (-> result),
          (-> {:ok, term()} | :stale),
          non_neg_integer()
        ) ::
          result
        when result: {:ok, term()} | {:error, term()}
  def run(
        %Prima.Instance{} = instance,
        {_kind, athanor_id, subject_id} = key,
        refresh_fun,
        recheck_fun,
        timeout_ms \\ @default_timeout_ms
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(subject_id) and
             subject_id != "" do
    do_run(instance, key, refresh_fun, recheck_fun, timeout_ms, 2)
  end

  defp do_run(_instance, _key, _refresh_fun, _recheck_fun, _timeout_ms, 0) do
    {:error, {:authorization_required, "token refresh contention did not settle"}}
  end

  defp do_run(instance, key, refresh_fun, recheck_fun, timeout_ms, attempts) do
    logger_metadata = Prima.LoggerContext.capture()

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        Prima.LoggerContext.restore(logger_metadata)

        contend(instance, key, refresh_fun, recheck_fun, timeout_ms)
      end)

    # The refresh runs on if its caller stops waiting, and writes the
    # bundle when it lands: its opening's close waits for it
    # (`Sanctum.Outstanding`).
    :ok = Sanctum.Outstanding.report(instance, :oauth_refresh, task.pid)

    # Allow time for the provider response, CAS write and conflict merge before
    # terminating the task; a rotated token must be persisted.
    case Task.yield(task, timeout_ms + 15_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:leader, {:done, result}}} ->
        result

      # The opening that held the CYFR's claim gave it up without leaving a
      # fresh bundle behind. Ask again as leader, bounded as a follower's
      # `:stale` is.
      {:ok, {:leader, :retry}} ->
        do_run(instance, key, refresh_fun, recheck_fun, timeout_ms, attempts - 1)

      {:ok, {:leader, :timeout}} ->
        {:error, {:authorization_required, "timed out waiting for a concurrent token refresh"}}

      {:ok, :follower_retry} ->
        case recheck_fun.() do
          {:ok, _} = fresh -> fresh
          :stale -> do_run(instance, key, refresh_fun, recheck_fun, timeout_ms, attempts - 1)
        end

      # An ended opening's leader is gone; what it did is not this
      # opening's refresh. Contend again, bounded as a `:stale` retry is.
      {:ok, :foreign_ended} ->
        do_run(instance, key, refresh_fun, recheck_fun, timeout_ms, attempts - 1)

      {:ok, :follower_timeout} ->
        {:error, {:authorization_required, "timed out waiting for a concurrent token refresh"}}

      {:exit, reason} ->
        # The exit reason is the host's to log, not the caller's to read —
        # and not the log's to spell out either: a crashed refresh's reason
        # can embed the very material this module guards (a
        # FunctionClauseError carries the oauth map with its refresh_token
        # in the failing frame's args; a KeyError from the cipher path
        # carries the keyring, under labels no key-roster sanitizer knows).
        # An exception exit is named by type only; anything else is
        # sanitized, its frames and calls reduced to their arity, and
        # bounded.
        Logger.warning("[Sanctum.OAuth.RefreshLock] refresh exited: #{describe_exit(reason)}")
        {:error, {:authorization_required, "the token refresh failed"}}

      nil ->
        {:error, {:authorization_required, "the token refresh timed out"}}
    end
  end

  # Lead, or follow this opening's leader until it ends. Another
  # activation's leader is waited out, and the caller contends again.
  defp contend(instance, key, refresh_fun, recheck_fun, timeout_ms) do
    case Registry.register(@registry, {instance.id, key}, instance.activation) do
      {:ok, _} ->
        {:leader, claimed(instance, key, refresh_fun, recheck_fun, timeout_ms)}

      {:error, {:already_registered, leader_pid}} ->
        ref = Process.monitor(leader_pid)

        # A leader already gone from the registry is followed: what a
        # follower does next is re-read the store, which is this opening's.
        foreign? =
          case Registry.lookup(@registry, {instance.id, key}) do
            [{^leader_pid, activation}] -> activation != instance.activation
            _gone -> false
          end

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} when foreign? -> :foreign_ended
          {:DOWN, ^ref, :process, _pid, _reason} -> :follower_retry
        after
          timeout_ms -> :follower_timeout
        end
    end
  end

  # This opening's turn on its own; now the CYFR's. The claim is released
  # whatever the refresh answered, including a raise, so the next opening
  # waits on a provider call and never on a lease.
  defp claimed(instance, key, refresh_fun, recheck_fun, timeout_ms) do
    claim_key = claim_key(key)

    with {:ok, owner} <- Arca.ControlPlane.owner(instance),
         {:ok, claim} <- JobClaims.claim(instance, @kind, claim_key, owner, @claim_lease_ms) do
      try do
        {:done, refresh_fun.()}
      after
        JobClaims.release(instance, claim)
      end
    else
      # No opening acts, or the one read here ended before the claim: the
      # store that holds the claim and the bundle is not this opening's,
      # and nothing is refreshed.
      refused when refused in [:none, {:error, :not_owner}] ->
        {:done, {:error, :database_error}}

      {:busy, _peer} ->
        await_peer(
          instance,
          claim_key,
          recheck_fun,
          System.monotonic_time(:millisecond) + timeout_ms
        )

      # The store that holds the claim is the store that holds the bundle:
      # a refresh serialized by nothing is the one thing that must not
      # happen quietly, and the write it would make needs the same store.
      {:error, :database_error} ->
        {:done, {:error, :database_error}}
    end
  end

  # Another opening holds the CYFR's claim. Read what it writes rather than POSTing
  # beside it; give up the wait at the deadline, and take the claim once
  # the row is free.
  defp await_peer(instance, claim_key, recheck_fun, deadline) do
    case recheck_fun.() do
      {:ok, _} = fresh ->
        {:done, fresh}

      :stale ->
        cond do
          System.monotonic_time(:millisecond) >= deadline ->
            :timeout

          peer_holds?(instance, claim_key) ->
            sleep_then(instance, claim_key, recheck_fun, deadline)

          true ->
            :retry
        end
    end
  end

  defp sleep_then(instance, claim_key, recheck_fun, deadline) do
    Process.sleep(@peer_poll_ms)
    await_peer(instance, claim_key, recheck_fun, deadline)
  end

  defp peer_holds?(instance, claim_key) do
    case JobClaims.read(instance, @kind, claim_key) do
      {:ok, claim} -> JobClaims.live?(instance, claim)
      # A row that vanished is free; a store that cannot answer is not
      # evidence that nobody holds it, so the wait goes on to its deadline.
      {:error, :not_found} -> false
      {:error, :database_error} -> true
    end
  end

  defp claim_key({_kind, athanor_id, subject_id}), do: athanor_id <> ":" <> subject_id

  defp describe_exit({%{__struct__: mod}, _stacktrace}), do: inspect(mod)
  defp describe_exit(%{__struct__: mod}), do: inspect(mod)
  defp describe_exit(reason) when is_atom(reason), do: inspect(reason)

  defp describe_exit(other) do
    other
    |> Prima.Sanitizer.sanitize()
    |> Prima.LogFilter.inspect_reason(limit: 20, printable_limit: 200)
  end
end
