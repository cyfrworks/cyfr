# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.JobClaims do
  @moduledoc """
  Who is running one of the server's singleton jobs: the one `job_claims`
  row a `(kind, key)` has (`Arca.Schemas.JobClaim`), taken, renewed and
  given up by compare-and-set against the database's clock. Rows only — no
  process holds a claim, so a claim outlives nothing but its lease.

  A claim is a mutual-exclusion token and authorizes **nothing**. Its
  holder reads and writes through the same tenant-scoped facades under the
  same actor as any other caller, so a `key` naming an athanor's
  credential is a name and not a reach. That is also why the table carries
  no `athanor_id`: several kinds have no athanor at all.

  Every function takes first the CYFR whose file holds the row (a
  `t:Prima.Instance.t/0`).

  `claim/5` takes an owner as an argument, and the row admits exactly one
  holder: two owners that both ask cost one wasted conditional update,
  never a second holder.

    * `claim/5` takes the row for `owner`: a fresh row at fence 1, or a
      takeover — fence raised by one — of a row whose lease ran out. A
      live claim of another owner answers `{:busy, claim}`; a live claim
      of the same owner answers itself unchanged, so an owner may ask on
      every tick. A takeover leaves `detail` exactly as it found it.
    * `renew/4` moves the lease forward, `record/3` writes `detail`
      without moving it, and `release/2` gives the row up by leaving its
      lease already run out. Each answers the row its own statement wrote
      (the statement's `RETURNING`), never the row read again after it: a
      read after the write could find a successor's claim and hand it to
      this holder, which could then release it.
    * `hold/2` is the same check as a step of a caller's locking
      transaction: the row is read at its owner and fence under the
      transaction's write lock, which keeps it so until the caller
      commits, and the lease is judged on the clock read under that
      lock.

  ## The fence

  `fence` rises on **every** write, so a renew is itself a
  compare-and-set and two writers cannot interleave. Each function is
  given the claim it is writing against (`t:held/0`) and answers the row
  it wrote, so a holder carries its own fence forward; a holder that has
  lost track of one reads the row again (`read/3`). Of the claim a caller
  hands back only `kind`, `key`, `owner` and `fence` are read — the row's
  identity and the compare-and-set expectation — and every other column
  is read from the row as it stands. Every row a function here answers is
  a plain map (`Arca.Data`).

  ## The two ways to lose, which a caller must tell apart

    * `:taken` — the row is no longer this owner's at this fence. Another
      owner holds it. **Stop.** Nothing issued under the old claim may land, and
      asking again would be taking it from a live holder.
    * `:lapsed` — the row still reads this owner and this fence, and the
      lease ran out before the write. Nobody has taken it yet. Stop
      acting, then ask for it again with `claim/5`, which wins it back if
      no other owner got there first.

  ## Whose claims they are

  A take, a renewal and a release are each written in a locking
  transaction whose first step verifies this opening's slot
  (`Arca.ControlPlane.verify_held/1`), and the claim's owner must be that
  slot's owner, or name it as its prefix (`activation/…`): an opening that
  ended between its caller's check and the write writes nothing, the
  take answered `{:error, :not_owner}` and a renewal or a release
  `:taken`.

  A job claim belongs to the opening that took it: its owner is that
  opening's activation. Where a claimant runs (`Arca.ControlPlane.claimed?/0`),
  a take, a renewal or a release whose owner is not the activation that
  acts now (`Arca.ControlPlane.owner/1`) is refused: a take answers
  `{:error, :not_owner}`, and a renewal or a release answers `:taken`, so
  an opening still waiting for the file's lease takes nothing, and a
  claim one opening took is never renewed or released under the next.
  Where none runs (the suites), the caller's owner stands. Either way a
  row is written only while it reads the owner and fence the caller
  names.

  ## At the opening's close

  `close/1` deletes every claim the closing opening owns, its activation
  or `activation/…`, in the same locking transaction behind the slot as a
  take, while the opening still holds the lease: a claim it took is not
  left for its successor to wait out, and no other opening's is touched.

  ## Authority and evidence

  Renewing is an act of authority, so it lands only while the authority
  still stands: a lease that has run out is not extended, it is asked for
  again. Recording is an act of evidence, so it lands while the identity
  that would record it is still the row's, lease or no lease.

  `detail` is that evidence, and it is what a successor inherits: a
  sweep's cursor, a count of failures. It is written in the same
  conditional statement as the rest, never in a second one, so a takeover
  racing it either loses or finds it whole. `record/3` does not renew: a
  failure must be counted without extending the lease, or an owner that
  cannot do its job keeps the claim through its own failures.

  The bytes of `detail` are the job's own business. This module carries
  them and compares nothing in them.

  ## The lease clock

  Every comparison is `Arca.ServerMetaStorage.now!/0`, the database's
  clock.
  """

  use Prima.InstanceParticipant

  import Ecto.Query

  require Logger
  require Prima.TestSeam

  alias Arca.Schemas.JobClaim

  # A takeover that loses its compare-and-set re-reads the row; past this
  # many rounds whoever keeps winning holds it.
  @rounds 3

  @typedoc """
  Why a write did not land. `:taken` is another owner holding the row; `:lapsed`
  is this holder's own lease having run out first.
  """
  @type lost :: :taken | :lapsed

  @typedoc """
  A claim as its holder carries it: the row's identity (`kind`, `key`)
  and the compare-and-set expectation (`owner`, `fence`). Any other key
  is ignored.
  """
  @type held :: %{
          required(:kind) => String.t(),
          required(:key) => String.t(),
          required(:owner) => String.t(),
          required(:fence) => pos_integer(),
          optional(atom()) => term()
        }

  @doc """
  The `key` of a job the CYFR has exactly one of — retention, the seed
  release, the notice of stored grants to make again. The kinds that name
  a thing of their own (a worker service, a credential) carry that thing's
  id instead.
  """
  @spec instance_key() :: String.t()
  def instance_key, do: "instance"

  @doc """
  Take the claim for `(kind, key)` on `instance`'s file on behalf of
  `owner`, for `lease_ms`.

  Raises on a kind the claim roster does not name: an
  undeclared singleton is a caller's bug, and answering `{:busy, …}` for
  one would leave its subject silently unclaimed.
  """
  @spec claim(Prima.Instance.t(), String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, map()}
          | {:busy, map()}
          | {:error, :not_owner | :database_error | :instance_closed}
  def claim(%Prima.Instance{} = instance, kind, key, owner, lease_ms)
      when is_binary(kind) and is_binary(key) and key != "" and is_binary(owner) and owner != "" and
             is_integer(lease_ms) and lease_ms > 0 do
    known!(kind)

    if acting?(instance, owner) do
      pause(:before_write)

      Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.claim", fn ->
        under_slot(instance, owner, fn -> take(kind, key, owner, lease_ms, @rounds) end)
        |> case do
          {:ok, answer} -> answer
          {:error, :not_owner} -> {:error, :not_owner}
          {:error, _rolled_back} -> {:error, :database_error}
        end
        |> after_write()
      end)
      |> Arca.Data.project()
    else
      {:error, :not_owner}
    end
  end

  @doc """
  Move `held`'s lease `lease_ms` past now, while it is still the row's
  owner and fence **and** its lease still stands.

  `:detail` in `opts` writes the claim's evidence in the same statement;
  omitted, whatever the row carries is kept.
  """
  @spec renew(Prima.Instance.t(), held(), pos_integer(), keyword()) ::
          {:ok, map()} | lost() | {:error, :database_error | :instance_closed}
  def renew(instance, held, lease_ms, opts \\ [])

  def renew(%Prima.Instance{} = instance, %{} = held, lease_ms, opts)
      when is_integer(lease_ms) and lease_ms > 0 and is_list(opts) do
    held = identity!(held)

    if acting?(instance, held.owner) do
      Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.renew", fn ->
        under_slot(instance, held.owner, fn ->
          checked_renew(held, lease_ms, Keyword.get(opts, :detail, :keep))
        end)
        |> case do
          {:ok, answer} -> answer
          {:error, :not_owner} -> :taken
          {:error, _rolled_back} -> {:error, :database_error}
        end
        |> after_write()
      end)
      |> Arca.Data.project()
    else
      :taken
    end
  end

  @doc """
  Inside a caller's `Arca.Repo.locking_transaction/2` on `instance`'s
  file: read `held`'s row at its owner and fence, then decide on the database's clock read under
  the transaction's write lock whether its lease still stands.

  `{:ok, claim}` is the row as read under the write lock, which nothing
  else can change before the caller commits. `:taken` and `:lapsed` mean
  what they mean for `renew/4`. A decision is never taken on an instant
  read before a wait for the lock: a holder that waited behind a release
  or a takeover finds the row gone from under its fence, and one that
  waited past its own lease finds it lapsed.

  Raises outside a transaction and on a store that cannot answer, so the
  caller's transaction rolls back.
  """
  @spec hold(Prima.Instance.t(), held()) :: {:ok, map()} | lost()
  # arca:db-raise-ok a step inside the caller's locking transaction; a raise rolls it back.
  # The caller's binding is `instance`'s, so binding it again runs in that
  # transaction, and a binding of another CYFR raises.
  def hold(%Prima.Instance{} = instance, %{} = held) do
    held = identity!(held)

    Arca.Instance.bind(instance, fn ->
      in_transaction!("hold/2")

      case held |> mine() |> Arca.Repo.one() do
        nil ->
          :taken

        %JobClaim{} = claim ->
          if unexpired?(claim, Arca.ServerMetaStorage.now!()),
            do: {:ok, Arca.Data.project(claim)},
            else: :lapsed
      end
    end)
  end

  @doc """
  Write `held`'s evidence, leaving its lease where it is.

  Lands while the row still reads this owner and fence, run out or not:
  what a successor inherits is worth keeping either way, and this extends
  nothing and takes nothing. `:taken` once another owner holds the row.
  """
  @spec record(Prima.Instance.t(), held(), String.t() | nil) ::
          {:ok, map()} | :taken | {:error, :database_error | :instance_closed}
  def record(%Prima.Instance{} = instance, %{} = held, detail)
      when is_binary(detail) or is_nil(detail) do
    held = identity!(held)

    Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.record", fn ->
      now = Arca.ServerMetaStorage.now!()

      case held
           |> mine()
           |> select([c], c)
           |> Arca.Repo.update_all(set: [detail: detail, fence: held.fence + 1, updated_at: now]) do
        {1, [claim]} -> {:ok, claim}
        {0, _} -> :taken
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Give `held` up: the row is left with its lease already run out, so the
  next owner takes it at once, and with its `detail` intact, so the next
  owner inherits what this one learned. `:taken` when the row is no
  longer this owner's at this fence, and then nothing is written.
  """
  @spec release(Prima.Instance.t(), held()) ::
          :ok | :taken | {:error, :database_error | :instance_closed}
  def release(%Prima.Instance{} = instance, %{} = held) do
    held = identity!(held)

    if acting?(instance, held.owner), do: give_up(instance, held), else: :taken
  end

  defp give_up(instance, held) do
    Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.release", fn ->
      under_slot(instance, held.owner, fn ->
        now = Arca.ServerMetaStorage.now!()

        case Arca.Repo.update_all(mine(held),
               set: [lease_until: now, fence: held.fence + 1, updated_at: now]
             ) do
          {1, _} -> :ok
          {0, _} -> :taken
        end
      end)
      |> case do
        {:ok, answer} -> answer
        {:error, :not_owner} -> :taken
        {:error, _rolled_back} -> {:error, :database_error}
      end
    end)
  end

  @doc "The claim row for `(kind, key)` on `instance`'s file as it reads now."
  @spec read(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  def read(%Prima.Instance{} = instance, kind, key) when is_binary(kind) and is_binary(key) do
    known!(kind)

    Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.read", fn ->
      case row(kind, key) do
        nil -> {:error, :not_found}
        claim -> {:ok, claim}
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Whether the lease of the claim `held` names still stands on the
  database's clock, read from the row as it stands: false once the row has left this
  owner and fence. False also when `instance`'s opening is not open here.
  """
  @spec live?(Prima.Instance.t(), held()) :: boolean()
  def live?(%Prima.Instance{} = instance, %{} = held) do
    held = identity!(held)

    Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.live?", false, fn ->
      case Arca.Repo.one(mine(held)) do
        nil -> false
        claim -> unexpired?(claim, Arca.ServerMetaStorage.now!())
      end
    end)
  end

  # ---- internal --------------------------------------------------------------

  @doc """
  The close of `instance`'s opening: every claim whose owner is its
  activation, or `activation/…`, deleted while it holds the lease (the
  moduledoc's "At the opening's close"). Always `:ok`: a delete that does
  not land is logged, and the claims are left to their leases.
  """
  @impl Prima.InstanceParticipant
  def close(%Prima.Instance{activation: activation} = instance) do
    # An activation is lowercase base32 (`Prima.Instance.new_activation/0`),
    # so a prefix compared byte for byte names its claims and no other's.
    prefix = activation <> "/"

    mine =
      from(c in JobClaim,
        where:
          c.owner == ^activation or
            fragment("substr(?, 1, ?) = ?", c.owner, ^byte_size(prefix), ^prefix)
      )

    case Arca.Repo.Errors.on_file(instance, "Arca.JobClaims.close", fn ->
           under_slot(instance, activation, fn -> Arca.Repo.delete_all(mine) end)
         end) do
      {:ok, {_deleted, _}} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Arca.JobClaims] the claims of the closing opening were not deleted " <>
            "(#{Prima.LoggerContext.shape(reason)}); they are left to their leases"
        )
    end
  catch
    kind, _reason ->
      Logger.error("[Arca.JobClaims] the close's delete of its claims failed: #{kind}")
      :ok
  end

  defp unexpired?(%JobClaim{lease_until: until}, now), do: DateTime.compare(until, now) == :gt

  # The clock is read here, after any lock the caller already holds, so the
  # lease comparison is never older than the write it decides.
  defp checked_renew(held, lease_ms, detail) do
    now = Arca.ServerMetaStorage.now!()

    sets =
      [lease_until: lease_end(now, lease_ms), fence: held.fence + 1, updated_at: now]
      |> with_detail(detail)

    held
    |> mine()
    |> where([c], c.lease_until > ^now)
    |> select([c], c)
    |> Arca.Repo.update_all(set: sets)
    |> landed(held)
  end

  defp in_transaction!(fun) do
    unless Arca.Repo.in_transaction?() do
      raise ArgumentError, "Arca.JobClaims.#{fun} runs inside a locking transaction"
    end
  end

  defp take(kind, key, _owner, _lease_ms, 0) do
    case row(kind, key) do
      nil -> {:error, :database_error}
      claim -> {:busy, claim}
    end
  end

  defp take(kind, key, owner, lease_ms, rounds) do
    now = Arca.ServerMetaStorage.now!()

    case row(kind, key) do
      nil ->
        case insert(kind, key, owner, lease_ms, now) do
          {:ok, claim} -> {:ok, claim}
          :lost -> take(kind, key, owner, lease_ms, rounds - 1)
        end

      %JobClaim{} = claim ->
        cond do
          unexpired?(claim, now) and claim.owner == owner ->
            {:ok, claim}

          unexpired?(claim, now) ->
            {:busy, claim}

          true ->
            case take_over(claim, owner, lease_ms, now) do
              {:ok, taken} -> {:ok, taken}
              :lost -> take(kind, key, owner, lease_ms, rounds - 1)
            end
        end
    end
  end

  # The unique index on `(kind, key)` decides a race between two first
  # claims: the loser inserts nothing and reads the winner's row. The
  # winner answers the row its statement inserted.
  defp insert(kind, key, owner, lease_ms, now) do
    row = %{
      id: Prima.UUID7.generate_id("jcl"),
      kind: kind,
      key: key,
      owner: owner,
      lease_until: lease_end(now, lease_ms),
      fence: 1,
      inserted_at: now,
      updated_at: now
    }

    case Arca.Repo.insert_all(JobClaim, [row], on_conflict: :nothing, returning: true) do
      {1, [claim]} -> {:ok, claim}
      {0, _} -> :lost
    end
  end

  # The row is taken only as it was read — same fence — and only while it
  # is still takeable. Both conditions carry weight: the holder renewing
  # between the read and this write raises the fence, so the take finds a
  # number it did not read and the live claim is kept; and a second taker
  # racing this one loses for the same reason. `detail` is untouched,
  # which is how a successor inherits what its predecessor learned.
  defp take_over(%JobClaim{} = claim, owner, lease_ms, now) do
    query =
      from(c in JobClaim,
        where: c.kind == ^claim.kind and c.key == ^claim.key and c.fence == ^claim.fence,
        where: c.lease_until <= ^now,
        select: c
      )

    case Arca.Repo.update_all(query,
           set: [
             owner: owner,
             lease_until: lease_end(now, lease_ms),
             fence: claim.fence + 1,
             updated_at: now
           ]
         ) do
      {1, [taken]} -> {:ok, taken}
      {0, _} -> :lost
    end
  end

  # Of a claim a caller hands back, only the row's identity and the
  # compare-and-set expectation are kept: nothing else it carries can
  # reach a write.
  defp identity!(%{kind: kind, key: key, owner: owner, fence: fence})
       when is_binary(kind) and is_binary(key) and is_binary(owner) and is_integer(fence),
       do: %{kind: kind, key: key, owner: owner, fence: fence}

  defp identity!(held),
    do: raise(ArgumentError, "not a held job claim: #{Prima.LoggerContext.shape(held)}")

  # The row while it is still this holder's, at the fence it read.
  defp mine(%{kind: kind, key: key, owner: owner, fence: fence}) do
    from(c in JobClaim,
      where: c.kind == ^kind and c.key == ^key and c.owner == ^owner and c.fence == ^fence
    )
  end

  defp landed({1, [claim]}, _held), do: {:ok, claim}

  # Nothing landed, and which of the two it is decides whether the caller
  # stops or asks again. The row still reading this holder's own owner and
  # fence means nobody has taken it and the lease alone ran out.
  defp landed({0, _}, %{owner: owner, fence: fence} = held) do
    case row(held.kind, held.key) do
      %JobClaim{owner: ^owner, fence: ^fence} -> :lapsed
      _taken_or_gone -> :taken
    end
  end

  defp with_detail(sets, :keep), do: sets
  defp with_detail(sets, detail), do: Keyword.put(sets, :detail, detail)

  defp row(kind, key),
    do: Arca.Repo.one(from(c in JobClaim, where: c.kind == ^kind and c.key == ^key))

  defp lease_end(now, lease_ms), do: DateTime.add(now, lease_ms, :millisecond)

  # `write` in a locking transaction whose first step verifies this
  # opening's slot and that `owner` is its owner's: the slot's activation
  # itself, or `activation/…` naming it. Rolls back `:not_owner` otherwise.
  # Where no claimant runs there is no slot, and the caller's owner stands.
  defp under_slot(instance, owner, write) do
    Arca.Repo.locking_transaction(fn ->
      case Arca.ControlPlane.member_slot(instance) do
        {:ok, :none} ->
          write.()

        {:ok, %{owner: activation} = slot} ->
          if owns?(owner, activation) and Arca.ControlPlane.verify_held(slot) == :ok,
            do: write.(),
            else: Arca.Repo.rollback(:not_owner)

        {:error, :not_owner} ->
          Arca.Repo.rollback(:not_owner)
      end
    end)
  end

  defp owns?(owner, activation),
    do: owner == activation or String.starts_with?(owner, activation <> "/")

  # A test's pause at `stage` of a write (`:before_write`, once the caller's
  # owner was judged and before the write's transaction opens;
  # `:after_write`, once it committed and before its answer returns), from
  # `:job_claims_pause`, a function of the stage, read only in a build
  # compiled with the test permission (`Prima.TestSeam`).
  defp pause(stage) do
    pause = Prima.TestSeam.value(nil, fn -> Application.get_env(:arca, :job_claims_pause) end)
    if is_function(pause, 1), do: pause.(stage)
    :ok
  end

  defp after_write(answer) do
    pause(:after_write)
    answer
  end

  # Whether `owner` may take, renew or release a claim now: only while an
  # opening of `instance` runs (`Arca.ControlPlane.claimable/1`), and then
  # the activation that acts (`Arca.ControlPlane.owner/1`) where a claimant
  # runs, and any owner the caller names where none does.
  defp acting?(instance, owner) do
    Arca.ControlPlane.claimable(instance) == :ok and
      (not Arca.ControlPlane.claimed?() or Arca.ControlPlane.owner?(instance, owner))
  end

  defp known!(kind) do
    if kind not in JobClaim.kinds(),
      do: raise(ArgumentError, "unknown job claim kind #{Prima.LoggerContext.shape(kind)}")
  end
end
