# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Tenancy.Caps do
  @moduledoc """
  The public-door caps: how many athanors a server holds, how many pairs a
  person may hold open, how many shared threads a person may create, how many
  people a shared thread may hold, and how many bytes an athanor may store.

  Each cap is a platform setting of the same name, read on every check
  through `Arca.PlatformSettings.effective/1`, so a cap an operator sets
  refuses the next creation over it with no restart (`CYFR_MAX_ATHANORS`,
  `CYFR_MAX_PAIRS_PER_PERSON`, `CYFR_MAX_SHARED_THREADS_PER_PERSON`,
  `CYFR_MAX_PEOPLE_PER_THREAD` and `CYFR_ATHANOR_STORAGE_BYTES` pin
  them). A `0` cap is off. An athanor's bytes ship with no ceiling (unset,
  as `0`), beside the per-call `max_request_size` and the per-scope file
  backstop, and an administrator who wants one sets it.

  How fast personal athanors are minted (`CYFR_MINT_PER_HOUR`) is a rate
  bound, not a cap: `Sanctum.Provisioning` reads it, and only unset leaves
  it unbounded.

  A cap whose value the store cannot answer refuses like a count that
  cannot be taken: `{:error, {:cap_unverifiable, key}}`, or
  `{:error, :storage_unverifiable}` for the byte cap. The caps refuse a
  stale value, so a store that has been unreachable past the accessor's
  cache is never read as a server with no caps.

  The athanors ship at 10,000 (`0` turns it off), so a server nobody
  configured is still bounded in how many it holds. The pairs a person
  holds, the shared threads a person creates, the people in one shared
  thread and the bytes ship off, absent meaning no limit, for an
  administrator to set. The pair cap counts the ACTIVE pairs a person
  sits in — an ended pair is archived and frees its place — and is asked
  for both people, since a pair is made for two. A pair is a shared
  thread of two (`Arca.SharedThreads.pair/3`).

  The shared thread caps are counted by `Arca.SharedThreads` and
  `Arca.SharedThreadMembers` through the port, under the locks of the
  write they bound: the people a creation or a pair seats for theirs, the
  thread's row for its seats and invitations.

  ## The port

  This module is the one implementation of `Prima.Caps`, the contract the
  layers below the tenancy domain ask their ceilings through. The port's
  two callbacks take the `%Prima.Actor{}` first — `check_counted/3` and
  `check_storage/2` — because a cap bounds what one tenant or one person
  holds, and which one that is comes from the authenticated caller and
  never from an argument. `Cyfr.Application` installs this module at
  boot; until it does, `Prima.Caps.impl!/0` raises rather than reading an
  uninstalled port as a server with no caps.

  `check_counted/2` is the tenancy domain's own spelling, for the mints
  and seats that decide which athanor a caller works in and so have no
  athanor to carry: it holds the policy, and the port's `check_counted/3`
  matches the actor and defers to it. One definition, two doors.

  The byte cap counts the athanor's whole tree — every scope — on every
  write, which is what `CYFR_ATHANOR_STORAGE_BYTES` claims to bound.
  A shipped copy is never refused by the cap — provisioning and a pull
  commit it exempt — but its bytes count in the total every later write
  is checked against. The check is check-then-write, deliberately
  unlocked: writes in flight together can each pass before any lands, so
  the cap can be passed by each of them, up to the per-call size ceiling.
  A landed write bumps the cached total for the next check, unless a usage
  walk that overlapped it cached a total read before it, which stands for
  up to its TTL (`Arca.Usage`). A per-athanor reservation lock would
  serialize all tenant writes to close that sliver.
  """

  @behaviour Prima.Caps

  @type key :: Prima.Caps.key()

  @keys Prima.Caps.keys()

  @doc """
  The cap set for `key`, `nil` when off, or `{:error, :unavailable}` when
  the store cannot answer it. Raises when no declaration is installed:
  nothing checks a cap before the host's boot installed one.
  """
  @spec get(Prima.Instance.t(), key()) :: {:ok, pos_integer() | nil} | {:error, :unavailable}
  def get(%Prima.Instance{} = instance, key) when key in @keys do
    case Arca.PlatformSettings.effective(instance, Atom.to_string(key)) do
      {:ok, n} when is_integer(n) and n > 0 ->
        {:ok, n}

      # 0 is off, and so is an unset storage cap.
      {:ok, _off} ->
        {:ok, nil}

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, reason} when reason in [:uninstalled, :unknown_key] ->
        raise "[Sanctum.Tenancy.Caps] the #{key} cap cannot be read: the setting is #{reason}"
    end
  end

  @doc """
  `check/2` over a current that must be counted first — and may not be
  countable. `count_fun` runs only while the cap is configured, and a
  count the store cannot answer refuses as
  `{:error, {:cap_unverifiable, key}}`: the same fail-closed posture as
  `check_storage/2`, because a cap that admits past its ceiling whenever
  the database blinks is not a cap. With the cap off, nothing is counted
  and nothing can refuse.
  """
  @spec check_counted(
          Prima.Instance.t() | Prima.Actor.t(),
          key(),
          (-> {:ok, non_neg_integer()} | {:error, term()})
        ) ::
          :ok
          | {:error, {:limit_reached, key(), pos_integer()}}
          | {:error, {:cap_unverifiable, key()}}
  def check_counted(%Prima.Instance{} = instance, key, count_fun)
      when key in @keys and is_function(count_fun, 0) do
    case get(instance, key) do
      {:ok, nil} ->
        :ok

      {:error, :unavailable} ->
        unreadable(key)

      {:ok, cap} ->
        case count_fun.() do
          {:ok, current} when is_integer(current) and current < cap ->
            :ok

          {:ok, _current} ->
            {:error, {:limit_reached, key, cap}}

          {:error, reason} ->
            require Logger

            Logger.warning(
              "[Sanctum.Tenancy.Caps] #{key} count failed: #{inspect(reason)}; " <>
                "refusing until it answers"
            )

            {:error, {:cap_unverifiable, key}}
        end
    end
  end

  # `Prima.Caps.check_counted/3`: the port's door onto the counted check
  # of the actor's CYFR.
  #
  # The actor is matched and read for its CYFR alone. What a counted cap bounds
  # is counted by the caller's own `count` — Arca counts the shared
  # threads and their seats, the tenancy domain counts athanors —
  # and each closure already names the tenant or the person it counts for.
  # Matching the actor is what keeps a caller from passing a bare key or a
  # context in its place.
  @impl Prima.Caps
  def check_counted(%Prima.Actor{instance: instance}, key, count)
      when key in @keys and is_function(count, 0),
      do: check_counted(instance, key, count)

  # A cap the store cannot answer is refused as unverifiable, never read
  # as off: a ceiling that lifts whenever the store blinks is not one.
  defp unreadable(key) do
    warn_unreadable(key)
    {:error, {:cap_unverifiable, key}}
  end

  defp warn_unreadable(key) do
    require Logger

    Logger.warning(
      "[Sanctum.Tenancy.Caps] the #{key} cap could not be read; refusing until it answers"
    )
  end

  # `Arca` keeps this current without re-walking: every successful tenant
  # write bumps the cached total by the bytes written (over-counting an
  # overwrite — the safe direction), and deletes drop it so reclaimed space
  # is recomputed. The TTL bounds the overwrite drift and backstops bytes
  # that arrive without passing through Arca at all.

  @doc """
  `:ok` while the athanor's storage, plus `incoming` bytes, stays under the
  `:athanor_storage_bytes` cap (or the cap is off). The one place the cap
  is computed — and its enforcement is mechanical, not a roster anyone
  remembers: the `Arca` write gate checks every tenant-scoped create by
  default (`Arca.put/4`'s `cap:` option), and `Arca.Overlay.commit_unit/4`
  checks whole units up front with the policy as a required argument.
  The uncapped-by-design set is whatever states `cap: :exempt` — grep it:
  the shipped copy (`Arca.Overlay.pull_shipped/2`), the serving of a
  committed revision (`Arca.Overlay`), scaffold and fork's `commit_unit`
  calls, and the date the storage collector writes on an undated prefix
  (`Arca.StorageGC`) — each moving shipped or already-committed bytes,
  or bookkeeping of its own, where failing half-way is worse than any
  over-cap state. A build's published output is checked like any other
  tenant write. Exempt bytes still count — usage accounting in `Arca`
  sees every tenant write.

  The count is one walk of the athanor's whole tree — entries, guest
  files, attachments, because a cap that bounds one subtree is not a cap
  on the athanor — read from a cache that `Arca` keeps current per write
  (bytes bumped on writes,
  dropped on deletes), so the hot path pays no walk at all.
  """
  @impl Prima.Caps
  @spec check_storage(Prima.Actor.t(), non_neg_integer()) :: Prima.Caps.storage_decision()
  # Read-then-write without a lock (the cached total, then the caller's
  # write): writes in flight together can each pass before any lands, each
  # up to the max write size, and a usage walk that overlapped writes can
  # cache a total read before them (`Arca.Usage`), so the cap can be passed
  # by more than the writes in flight at once — accepted, the same call
  # Prima.RateLimiter documents for its ingress buckets.
  def check_storage(%Prima.Actor{} = actor, incoming) when is_integer(incoming) do
    case get(actor.instance, :athanor_storage_bytes) do
      {:ok, nil} ->
        :ok

      {:error, :unavailable} ->
        warn_unreadable(:athanor_storage_bytes)
        {:error, :storage_unverifiable}

      {:ok, cap} ->
        case athanor_bytes(actor) do
          {:ok, bytes} when bytes + incoming > cap ->
            {:error, {:limit_reached, :athanor_storage_bytes, cap}}

          {:ok, _bytes} ->
            :ok

          {:error, :storage_unverifiable} = error ->
            error
        end
    end
  end

  # The cache discipline is `Arca.Usage`'s; the fail-closed mapping is
  # this cap's own: a walk that cannot answer must refuse the write —
  # treating an unreadable tree as empty would let writes march past the
  # ceiling. The failure is never cached: the next check walks again.
  defp athanor_bytes(%Prima.Actor{athanor_id: id} = actor) when is_binary(id) and id != "" do
    case Arca.Usage.athanor_bytes(actor) do
      {:ok, bytes} ->
        {:ok, bytes}

      {:error, reason} ->
        require Logger

        Logger.warning(
          "[Sanctum.Tenancy.Caps] usage walk failed for #{id}: " <>
            "#{inspect(reason)}; refusing capped writes until it answers"
        )

        {:error, :storage_unverifiable}
    end
  end

  # An actor with no resolved athanor names no tree, so there is no total
  # to compare against the ceiling. That is unverifiable, not zero: a
  # `{:ok, 0}` here would read an unresolved tenant as an empty athanor and
  # admit the write, which is the refusal-as-silence the tenancy rules
  # forbid. Nothing reaches it through the `Arca` gate, which refuses such
  # an actor first; it is the backstop for a direct caller.
  defp athanor_bytes(%Prima.Actor{}), do: {:error, :storage_unverifiable}
end
