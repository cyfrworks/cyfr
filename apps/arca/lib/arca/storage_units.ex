# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.StorageUnits do
  @moduledoc """
  The `storage_units` pointer rows and their `storage_commits` journal:
  what publishes a unit under a seeded root.

  A unit's objects prove nothing. A unit is published when its row names a
  committed revision, and the journal records that same commit; a complete
  object set no row names is staging, a loser's remains or hand-laid
  bytes. Rows only: this module moves no object and reads no tree
  (`Arca.Overlay` runs the write protocol over it).

  ## The write protocol's row half

  The draft is the unit's one write lease: whoever holds it owns every
  transition of the unit — the next commit, its release, its removal —
  and nobody else may make one until it is given back, its writer is
  gone, or it has outlived `draft_ttl_ms/0`.

  A token names its writer (`new_writer_token/2`): the activation of the
  server it writes from — the slot's node, owner and generation — and,
  for a provisioning attempt, the claim's owner and fence. Every writer
  of a server takes the unit's in-server fence before it takes the draft
  (`Arca.Overlay`), so a taker holding the fence knows that no live
  writer of its own activation holds the draft.

    1. `register_draft/4` gives the unit's one draft to a writer's token.
       The draft is free when nobody holds it, when the caller already
       does, when its token names the caller's own activation, when the
       store reads the activation or the claim its token names as no
       longer live (`Arca.ControlPlane.verify_held/1`,
       `Arca.ProvisioningClaims.hold?/4`), or when it was registered
       longer ago than `draft_ttl_ms/0`. A token naming a live other
       writer is refused `:unit_busy`, and so is one naming no writer,
       which waits out the lifetime.
    2. The writer stages its objects under the revision's prefix
       (`Arca.Storage.UnitLocator.revision_prefix/2`), outside any
       transaction.
    3. `stamped_commit/6` is one short transaction: it verifies the writing
       server still holds its slot, rechecks that the row is
       the actor's athanor's and not retired, compares the pointer with
       the revision the writer staged against and the draft token with the
       writer's, moves the pointer and appends exactly one journal row. Of
       two writers with one expected revision exactly one commits. The
       token is KEPT: the writer still holds the unit until its release,
       so no other commit can land and no removal can delete between its
       commit and its release.
    4. `release_served/4` is the finish's one short transaction: it gives
       the draft back only while the pointer still names the revision the
       writer served and the token is still the writer's. A writer whose
       token was taken — it stalled past the draft's lifetime, or the
       store read its server's slot or its claim as lost — is told
       `:stale_writer` and has published nothing a reader will keep.

  A removal takes the same lease: `stamped_retire/4` verifies the
  writing server's slot as a commit does, moves the row to `retiring`
  under a token of its own, the deleter deletes the retired revision's
  prefix while it holds it, and `finish_retire/4` retires the row. The
  deleter's token names its writer as any token does. A registration or
  another removal against a `retiring` row is refused `:unit_busy` while
  that token's writer lives, and a commit against it `:stale_writer`.

  The draft's lifetime is judged on the database's clock
  (`Arca.ServerMetaStorage.now!/0`), as every lease is: the instant a
  draft is registered, taken or given back is written from it and
  compared against it.

  `abandon_draft/3` gives a draft back without committing: a writer whose
  revision was refused, whose finish failed or whose section raised,
  threw or exited hands the unit back through it at once. A writer
  killed outright gives nothing back: the next taker frees its draft by
  the rule of step 1, and the collector gives back a draft no writer
  comes back to — a server that crashed — once it has outlived the
  lifetime.

  ## The projection generation

  A commit and a retirement each change what the root's domain projection
  must show, so each raises the root's epoch in its own transaction and
  writes the unit's change row at that generation, not ready
  (`Arca.StorageProjectionRoots.advance!/3`); it is announced once the
  transaction commits. `stamped_commit/6` and `stamped_retire/4` answer
  the generation, which the writer marks ready once the release or the
  delete it names has finished and the draft is given back
  (`Arca.StorageProjectionChanges.mark_ready/5`). A retirement writes its
  tombstone even for a unit no row named before it, and the row it makes
  is the lease it holds.
  Registering, abandoning and releasing a draft change nothing a reader
  sees, and stamp nothing.

  ## Tenancy

  Every function takes the `Prima.Actor` first, runs bound to its CYFR
  (`{:error, :instance_closed}` when that opening is not open here) and
  scopes every query to its athanor. A write for the server asks its slot
  first, and a closed opening holds none: `{:error, :not_owner}`. An actor
  with no athanor is refused as `{:error, :no_athanor}` before any query.
  A store that cannot answer is `{:error, :outcome_unknown}`: the outcome
  is unknown and nothing may be assumed.
  """

  import Ecto.Query, only: [from: 2]
  import Arca.QueryHelpers, only: [where_athanor: 2]

  alias Arca.Schemas.{StorageCommit, StorageUnit}
  alias Arca.{StorageProjectionChanges, StorageProjectionRoots}

  @draft_ttl_ms :timer.minutes(15)

  @type refusal :: {:error, :no_athanor | :outcome_unknown | :instance_closed}

  @typedoc "What a commit records beside the pointer move."
  @type identity :: %{
          required(:new_revision) => String.t(),
          required(:content_identity) => String.t(),
          required(:commit_identity) => String.t()
        }

  @doc "How long a registered draft holds its unit against another writer."
  @spec draft_ttl_ms() :: pos_integer()
  def draft_ttl_ms, do: @draft_ttl_ms

  @doc "A fresh revision name: time-ordered, and safe as one path segment."
  @spec new_revision() :: String.t()
  def new_revision, do: Prima.UUID7.generate_id("rev")

  @doc """
  A fresh writer token naming its writer: the server as it stands
  (`Arca.ControlPlane.member_slot/1`), or the provisioning attempt that
  `:claim` in `opts` names, as `stamped_commit/6` reads them. A server
  that holds no slot gets none: `{:error, :not_owner}`.
  """
  @spec new_writer_token(Prima.Actor.t(), keyword()) :: {:ok, String.t()} | {:error, :not_owner}
  def new_writer_token(%Prima.Actor{} = actor, opts) when is_list(opts) do
    with {:ok, writer} <- writer(actor, Keyword.get(opts, :claim)), do: {:ok, token(writer)}
  end

  @doc """
  Give the unit's draft to `writer_token`, answering the row as the writer
  must stage against it: `current_revision` is the revision its commit
  will expect.

  A unit never seen gets a `draft` row. A `committed` row keeps its state
  and its pointer — readers keep the committed revision while the next is
  staged. A `retired` row becomes a `draft` again with no pointer; the
  journal keeps its earlier commits. So does a `retiring` row whose
  deleter is gone: what it left of the unit is the collector's, and the
  next commit's to supersede. Registering again with the same token
  holds, and renews the lease. Whether the draft is free is the write
  protocol's step 1, judged in this one locking transaction. The caller
  holds the unit's in-server fence (`Arca.Overlay`): that is what lets a
  draft of its own activation go. `{:error, :unit_busy}` when another
  writer's live draft holds the unit — a commit being staged or
  finished, or a removal under way.
  """
  @spec register_draft(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, StorageUnit.t()} | {:error, :unit_busy} | refusal()
  def register_draft(%Prima.Actor{} = actor, root, unit_key, writer_token)
      when is_binary(root) and is_binary(unit_key) and is_binary(writer_token) and
             writer_token != "" do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "register_draft", fn ->
        Arca.Repo.locking_transaction(fn ->
          now = Arca.ServerMetaStorage.now!()
          ensure_row(athanor, root, unit_key, now)
          gone = gone_holder(actor, fetch(athanor, root, unit_key), writer_token)
          take_draft(athanor, root, unit_key, writer_token, gone, now)

          case fetch(athanor, root, unit_key) do
            %StorageUnit{draft_writer_token: ^writer_token} = unit -> unit
            _another_writers -> Arca.Repo.rollback(:unit_busy)
          end
        end)
      end)
    end
  end

  @doc """
  Give a draft back without committing: the token is cleared if it is
  still `writer_token`; a unit that was never committed is retired, a
  committed unit keeps its pointer, and a `retiring` unit — its deleter
  giving up or dead — is retired. Idempotent — a draft another writer has
  since taken is left alone.
  """
  @spec abandon_draft(Prima.Actor.t(), StorageUnit.t(), String.t()) :: :ok | refusal()
  def abandon_draft(%Prima.Actor{} = actor, %StorageUnit{} = unit, writer_token)
      when is_binary(writer_token) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "abandon_draft", fn -> release_draft(athanor, unit.id, writer_token) end)
    end
  end

  @doc """
  The unit's row as `writer_token` holds it — the check a release, a
  repair or a removal makes immediately before it touches a revision's
  prefix, under the overlay's node-local fence. `{:error, :stale_writer}`
  when the row is gone or its draft is no longer this writer's: the token
  was taken after it outlived the draft's lifetime, or by a taker that
  read its writer as gone, and the unit is its taker's.
  """
  @spec held(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          {:ok, StorageUnit.t()} | {:error, :stale_writer} | refusal()
  def held(%Prima.Actor{} = actor, root, unit_key, writer_token)
      when is_binary(root) and is_binary(unit_key) and is_binary(writer_token) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "held", fn -> held_by(fetch(athanor, root, unit_key), writer_token) end)
    end
  end

  @doc """
  The finish's release: one short transaction that gives the draft back
  only while the row is committed at `revision` and the draft is still
  `writer_token`'s — the revision's prefix is then read through the
  pointer alone, and the next writer may take the unit. `{:error, :stale_revision}` when the
  token is still the writer's but the pointer does not name `revision`;
  `{:error, :stale_writer}` when the draft is no longer the writer's. In
  neither case is anything changed.
  """
  @spec release_served(Prima.Actor.t(), StorageUnit.t(), String.t(), String.t()) ::
          :ok | {:error, :stale_revision | :stale_writer} | refusal()
  def release_served(%Prima.Actor{} = actor, %StorageUnit{} = unit, writer_token, revision)
      when is_binary(writer_token) and is_binary(revision) do
    with {:ok, athanor} <- tenant(actor),
         :ok <- owned(athanor, unit) do
      rescuing_db(actor, "release_served", fn ->
        served =
          from(u in where_athanor(StorageUnit, athanor),
            where:
              u.id == ^unit.id and u.state == "committed" and
                u.current_revision == ^revision and u.draft_writer_token == ^writer_token
          )

        case Arca.Repo.update_all(served,
               set: [draft_writer_token: nil, updated_at: Arca.ServerMetaStorage.now!()]
             ) do
          {1, _} ->
            :ok

          {0, _} ->
            case Arca.Repo.one(
                   from(u in where_athanor(StorageUnit, athanor), where: u.id == ^unit.id)
                 ) do
              %StorageUnit{draft_writer_token: ^writer_token} -> {:error, :stale_revision}
              _taken_or_gone -> {:error, :stale_writer}
            end
        end
      end)
    end
  end

  @doc """
  Publish a staged revision: one transaction that moves the pointer from
  `expected_revision` (nil for a unit never committed) to
  `identity.new_revision`, sets the state `committed` and appends one
  journal row — or does none of it. The draft token stays the writer's:
  the writer holds the unit until `release_served/4`, so nothing lands
  over the revision between its commit and its release. Answers
  `{:committed, generation}`, the projection generation the commit
  stamped on the unit — the one `Arca.StorageProjectionChanges.mark_ready/5`
  is handed once the committed revision is served — or
  `:stale_revision` when the pointer moved, `:stale_writer` when the draft
  is no longer the writer's, `:missing_unit` for a row that is absent,
  retired, retiring or another athanor's, `:not_owner` when the writing
  server does not hold its slot.

  The slot is the one this server holds as the commit begins
  (`Arca.ControlPlane.member_slot/1`, a term read), and the locking
  transaction verifies it live before it touches the row
  (`Arca.ControlPlane.verify_held/1`): a takeover of the server's slot
  either lands first, and the pointer does not move, or waits for the
  transaction's write lock until the commit has landed. A server's
  cached standing outlives the row it stands for by up to a
  renewal, so the cached check every gate makes on the way in is never
  what lets a pointer move.

  `:claim` in `opts` — `%{owner: owner, fence: fence, slot: slot}`, a
  provisioning claim and the server's slot it was taken under — makes the
  commit a provisioning attempt's: the transaction verifies THAT slot and
  holds THAT claim (`Arca.ProvisioningClaims.hold?/4`) in place of the
  slot the server holds now, so an attempt whose server lost its slot, or
  whose claim a successor took, moves no pointer even after the server
  has won a newer slot back. Either loss answers `{:error, :not_owner}`.
  Without it the writer is the server as it stands.

  `verify:` in `opts`, a function of no arguments, is the higher owner's
  check, asked inside the same transaction once the writer is verified
  and before the pointer moves: anything but `:ok` refuses the commit
  with that answer and moves nothing. It reads only its owner's rows,
  calls no network and writes nothing. Every transaction takes the one
  write lock (`Arca.Repo.locking_transaction/2`), so what it read stands
  until the commit lands.
  """
  @spec stamped_commit(
          Prima.Actor.t(),
          StorageUnit.t(),
          String.t() | nil,
          String.t(),
          identity(),
          keyword()
        ) ::
          {:committed, pos_integer()}
          | {:error,
             :stale_revision
             | :stale_writer
             | :missing_unit
             | :not_owner
             | :outcome_unknown
             | :no_athanor
             | :instance_closed
             | term()}
  def stamped_commit(
        %Prima.Actor{} = actor,
        %StorageUnit{} = unit,
        expected_revision,
        writer_token,
        %{new_revision: new_revision, content_identity: content, commit_identity: who} = identity,
        opts \\ []
      )
      when is_binary(writer_token) and is_binary(new_revision) and is_binary(content) and
             is_binary(who) and (is_nil(expected_revision) or is_binary(expected_revision)) and
             is_list(opts) do
    with {:ok, athanor} <- tenant(actor),
         :ok <- owned(athanor, unit),
         {:ok, writer} <- writer(actor, Keyword.get(opts, :claim)) do
      rescuing_db(actor, "commit", fn ->
        move_pointer(
          actor,
          athanor,
          unit,
          expected_revision,
          writer_token,
          identity,
          {writer, Keyword.get(opts, :verify)}
        )
      end)
    end
  end

  # Who a commit or a removal is written for: the server as it stands, or
  # the provisioning attempt a claim names, with the slot it was taken
  # under. A server that holds no slot is refused before any transaction.
  defp writer(%Prima.Actor{instance: instance}, nil) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance), do: {:ok, {:member, slot}}
  end

  defp writer(_actor, %{owner: owner, fence: fence, slot: slot})
       when is_binary(owner) and is_integer(fence),
       do: {:ok, {:claim, owner, fence, slot}}

  # Inside the commit's or the removal's locking transaction: the server's
  # slot verified live, or the attempt's slot verified and its claim held.
  defp writes?(_actor, {:member, slot}), do: Arca.ControlPlane.verify_held(slot) == :ok

  defp writes?(actor, {:claim, owner, fence, slot}),
    do: Arca.ProvisioningClaims.hold?(actor, owner, fence, slot)

  @doc """
  The committed pointer of one unit, for a reader to resolve once per
  operation. A draft never committed, a unit being removed and a retired
  unit are `{:error, :not_found}`: readers see no unit.
  """
  @spec current(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found} | refusal()
  def current(%Prima.Actor{} = actor, root, unit_key)
      when is_binary(root) and is_binary(unit_key) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "current", fn ->
        case fetch(athanor, root, unit_key) do
          %StorageUnit{state: "committed"} = unit -> {:ok, unit}
          _absent_draft_or_retired -> {:error, :not_found}
        end
      end)
    end
    |> Arca.Data.project()
  end

  @doc "Every committed pointer under a root, by unit key — the batch form of `current/3`."
  @spec current_under(Prima.Actor.t(), String.t()) ::
          {:ok, %{String.t() => map()}} | refusal()
  def current_under(%Prima.Actor{} = actor, root) when is_binary(root) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "current_under", fn -> {:ok, committed_under(athanor, root)} end)
    end
    |> Arca.Data.project()
  end

  @doc """
  The content identity of every committed unit under a root whose key
  starts with `prefix`, by unit key: the journal row's `content_identity`
  for the revision the pointer names, read in one query from the rows
  alone, so it names exactly the bytes a reader of that revision gets.
  A committed pointer whose journal row is missing answers no identity
  for it (`nil`).
  """
  @spec identities_under(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, %{String.t() => {String.t(), String.t() | nil}}} | refusal()
  def identities_under(%Prima.Actor{} = actor, root, prefix)
      when is_binary(root) and is_binary(prefix) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "identities_under", fn ->
        rows =
          from(u in where_athanor(StorageUnit, athanor),
            left_join: c in StorageCommit,
            on:
              c.storage_unit_id == u.id and c.athanor_id == u.athanor_id and
                c.new_revision == u.current_revision,
            where: u.root == ^root and u.state == "committed",
            select: {u.unit_key, u.current_revision, c.content_identity}
          )
          |> Arca.Repo.all()
          |> Enum.filter(fn {key, _revision, _identity} -> String.starts_with?(key, prefix) end)

        {:ok, Map.new(rows, fn {key, revision, identity} -> {key, {revision, identity}} end)}
      end)
    end
    |> Arca.Data.project()
  end

  @doc """
  Begin a unit's removal: one locking transaction that takes the unit's
  draft under a fresh token naming its writer — making the row first when the unit never
  had one — moves the row to `retiring` — readers see no unit from here
  on — and writes the unit's tombstone, not ready, at a new projection
  generation. Answers `{:retiring, generation, token}`:
  the deleter deletes the retired revision's prefix while it holds the
  token, marks the tombstone ready once the tenant delete returns
  (`Arca.StorageProjectionChanges.mark_ready/5`, revision nil) and then
  calls `finish_retire/4`. While the row is `retiring` no commit lands,
  no draft is registered and no second removal begins.

  A unit already retired is taken the same way: a removal that died or
  whose delete was refused left bytes the next removal clears under the
  lease. A unit that never had a row gets one, as a writer's registration
  would give it, and is taken the same way: it has no revision to
  delete, and a first publication landing meanwhile is refused or
  refuses the removal. A draft is taken by the write protocol's step 1,
  as a registration takes it. `{:error,
  :unit_busy}` when another writer's live draft holds the unit — a
  commit being staged or finished, or another removal — and nothing is
  written: the caller asks again once that writer is done.

  The writer is verified before the row moves, in this transaction, as
  `stamped_commit/6` verifies a commit's: the slot this server holds as
  the removal begins (`Arca.ControlPlane.member_slot/1`), verified live
  in the locking transaction (`Arca.ControlPlane.verify_held/1`), so a
  server whose slot a successor took over retires
  nothing and deletes nothing, however its cached standing reads, and is
  answered `{:error, :not_owner}`. `:claim` in `opts` is
  `stamped_commit/6`'s: a provisioning attempt's retirement — the cleanup
  of a unit its own publish committed — lands only while the attempt
  still holds its claim and the slot it was taken under, both held in
  this transaction before the row moves, and answers
  `{:error, :not_owner}` with nothing retired otherwise, so a resumed
  stale attempt never retires its successor's unit.
  """
  @spec stamped_retire(Prima.Actor.t(), String.t(), String.t(), keyword()) ::
          {:retiring, pos_integer(), String.t()}
          | {:error, :not_owner | :unit_busy}
          | refusal()
  def stamped_retire(%Prima.Actor{} = actor, root, unit_key, opts \\ [])
      when is_binary(root) and is_binary(unit_key) and is_list(opts) do
    with {:ok, athanor} <- tenant(actor),
         {:ok, writer} <- writer(actor, Keyword.get(opts, :claim)) do
      token = token(writer)

      answer =
        rescuing_db(actor, "retire", fn ->
          Arca.Repo.locking_transaction(fn ->
            unless writes?(actor, writer), do: Arca.Repo.rollback(:not_owner)

            case retire_row(actor, athanor, root, unit_key, token) do
              :unit_busy -> Arca.Repo.rollback(:unit_busy)
              :retiring -> tombstone!(actor, root, unit_key)
            end
          end)
        end)

      case answer do
        {:ok, generation} ->
          StorageProjectionChanges.announce(actor.instance, athanor, root, generation, false)
          {:retiring, generation, token}

        {:error, _} = refusal ->
          refusal
      end
    end
  end

  @doc """
  End a unit's removal: the row `stamped_retire/4` moved to `retiring`
  becomes `retired` and its token is cleared, in one short transaction,
  only while the token is still `token` — the retired revision's prefix
  is then deleted, or the delete was refused and left bytes the collector
  or a later drop clears.
  `{:error, :stale_writer}` when the row is no longer this deleter's: a
  writer took the unit once the token had outlived the draft's lifetime
  or named a deleter the store read as gone.
  """
  @spec finish_retire(Prima.Actor.t(), String.t(), String.t(), String.t()) ::
          :ok | {:error, :stale_writer} | refusal()
  def finish_retire(%Prima.Actor{} = actor, root, unit_key, token)
      when is_binary(root) and is_binary(unit_key) and is_binary(token) do
    with {:ok, athanor} <- tenant(actor) do
      rescuing_db(actor, "finish_retire", fn ->
        retiring =
          from(u in by_key(where_athanor(StorageUnit, athanor), root, unit_key),
            where: u.state == "retiring" and u.draft_writer_token == ^token
          )

        case Arca.Repo.update_all(retiring,
               set: [
                 state: "retired",
                 draft_writer_token: nil,
                 updated_at: Arca.ServerMetaStorage.now!()
               ]
             ) do
          {1, _} -> :ok
          {0, _} -> {:error, :stale_writer}
        end
      end)
    end
  end

  defp tombstone!(actor, root, unit_key) do
    StorageProjectionRoots.advance!(actor, root, %{
      unit_key: unit_key,
      ready: false,
      tombstone: true,
      source_revision: nil
    })
  end

  # ---------------------------------------------------------------------------
  # Tenancy and the outage spelling
  # ---------------------------------------------------------------------------

  # The refusal that precedes every query: no athanor, no rows.
  defp tenant(%Prima.Actor{athanor_id: id}) when is_binary(id) and id != "", do: {:ok, id}
  defp tenant(%Prima.Actor{}), do: {:error, :no_athanor}

  # A row handed back by a caller is still checked against the actor: a
  # struct is not proof of whose unit it is.
  defp owned(athanor, %StorageUnit{athanor_id: athanor}), do: :ok
  defp owned(_athanor, %StorageUnit{}), do: {:error, :missing_unit}

  # Bound to the actor's CYFR, whose file holds the rows.
  defp rescuing_db(actor, entry, fun) do
    case Arca.Repo.Errors.on_file(actor, "Arca.StorageUnits.#{entry}", fun) do
      {:error, :database_error} -> {:error, :outcome_unknown}
      answer -> answer
    end
  end

  # ---------------------------------------------------------------------------
  # Rows
  # ---------------------------------------------------------------------------

  defp fetch(athanor, root, unit_key) do
    StorageUnit
    |> where_athanor(athanor)
    |> by_key(root, unit_key)
    |> Arca.Repo.one()
  end

  defp by_key(query, root, unit_key),
    do: from(u in query, where: u.root == ^root and u.unit_key == ^unit_key)

  # Insert-if-absent, so two first writers of one key both find a row to
  # contend for instead of one of them raising on the unique index.
  defp ensure_row(athanor, root, unit_key, now) do
    row = %{
      id: Prima.UUID7.generate_id("unit"),
      athanor_id: athanor,
      root: root,
      unit_key: unit_key,
      state: "draft",
      inserted_at: now,
      updated_at: now
    }

    Arca.Repo.insert_all(StorageUnit, [row],
      on_conflict: :nothing,
      conflict_target: [:athanor_id, :root, :unit_key]
    )
  end

  # One conditional update each, so the take is atomic: a draft is free
  # when nobody holds it, when this writer already does, when it is
  # `gone`'s, the token of a writer that cannot be running
  # (`gone_holder/3`), or when its holder registered longer ago than the
  # draft lives, on the database's clock `now` was read from. A retired
  # row, and a retiring one whose deleter is gone, come back as a draft
  # with no pointer.
  defp take_draft(athanor, root, unit_key, writer_token, gone, now) do
    free =
      from(u in by_key(where_athanor(StorageUnit, athanor), root, unit_key),
        where:
          is_nil(u.draft_writer_token) or
            u.draft_writer_token in ^Enum.reject([writer_token, gone], &is_nil/1) or
            u.updated_at < ^expiry(now)
      )

    {revived, _} =
      Arca.Repo.update_all(from(u in free, where: u.state in ["retired", "retiring"]),
        set: [
          state: "draft",
          current_revision: nil,
          draft_writer_token: writer_token,
          updated_at: now
        ]
      )

    if revived == 0 do
      Arca.Repo.update_all(from(u in free, where: u.state in ["draft", "committed"]),
        set: [draft_writer_token: writer_token, updated_at: now]
      )
    end

    :ok
  end

  # When a token registered before this moment, on the database's clock, has
  # outlived the draft.
  defp expiry(now), do: DateTime.add(now, -@draft_ttl_ms, :millisecond)

  defp held_by(%StorageUnit{draft_writer_token: token} = unit, token), do: {:ok, unit}
  defp held_by(_another_writers_or_gone, _token), do: {:error, :stale_writer}

  # The token of a draft whose writer cannot be running, which a take
  # frees before the draft's lifetime, read inside the take's locking
  # transaction: one naming the taker's own activation — the taker holds
  # the unit's in-server fence, which every writer of its server holds
  # for the draft's whole life — or one whose server's slot, or whose
  # provisioning claim, the store reads as no longer live. A live other
  # writer's token is nil, and so is one naming no writer: it waits out
  # the lifetime. `hold?/4` stamps a live claim's last touch, as a
  # commit's check of its own claim does; nothing else about it changes.
  defp gone_holder(actor, %StorageUnit{draft_writer_token: held}, own)
       when is_binary(held) and held != own do
    case {named(held), named(own)} do
      {nil, _own} -> nil
      {holder, mine} -> if same_activation?(holder, mine) or gone?(actor, holder), do: held
    end
  end

  defp gone_holder(_actor, _free_or_own, _own), do: nil

  defp same_activation?(%{activation: activation}, %{activation: activation}), do: true
  defp same_activation?(_holder, _mine), do: false

  defp gone?(actor, %{claim: {owner, fence}, slot: slot}),
    do: not Arca.ProvisioningClaims.hold?(actor, owner, fence, slot)

  defp gone?(_actor, %{slot: slot}), do: Arca.ControlPlane.verify_held(slot) == :lost

  # A token is a fresh id, then the writer it names as base64url JSON:
  # the activation its server writes under — a slot's node, owner and
  # generation, or the bare node of a server where no claimant runs — and
  # a provisioning attempt's claim. The column is text, so no schema
  # changes.
  defp token(writer) do
    Prima.UUID7.generate_id("wrt") <>
      "." <> Base.url_encode64(Jason.encode!(writer_fields(writer)), padding: false)
  end

  defp writer_fields({:member, slot}), do: activation_fields(slot)

  defp writer_fields({:claim, owner, fence, slot}),
    do: Map.merge(activation_fields(slot), %{"claim" => owner, "fence" => fence})

  defp activation_fields(%{node: node, owner: owner, generation: generation}),
    do: %{"node" => node, "owner" => owner, "generation" => generation}

  defp activation_fields(:none), do: %{"node" => Atom.to_string(node())}

  # The writer a token names, or nil for one that names none.
  defp named(token) do
    with [_id, encoded] <- String.split(token, ".", parts: 2),
         {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, %{"node" => node} = fields} when is_binary(node) <- Jason.decode(json),
         {:ok, activation, slot} <- activation(fields),
         {:ok, claim} <- claim(fields) do
      %{activation: activation, slot: slot, claim: claim}
    else
      _names_none -> nil
    end
  end

  defp activation(%{"node" => node, "owner" => owner, "generation" => generation})
       when is_binary(owner) and is_integer(generation),
       do: {:ok, {node, owner, generation}, %{node: node, owner: owner, generation: generation}}

  defp activation(%{"node" => node} = fields)
       when not is_map_key(fields, "owner") and not is_map_key(fields, "generation"),
       do: {:ok, {node, :none}, :none}

  defp activation(_malformed), do: :error

  defp claim(%{"claim" => owner, "fence" => fence}) when is_binary(owner) and is_integer(fence),
    do: {:ok, {owner, fence}}

  defp claim(fields) when not is_map_key(fields, "claim"), do: {:ok, nil}
  defp claim(_malformed), do: :error

  defp release_draft(athanor, id, writer_token) do
    now = Arca.ServerMetaStorage.now!()

    held =
      from(u in where_athanor(StorageUnit, athanor),
        where: u.id == ^id and u.draft_writer_token == ^writer_token
      )

    Arca.Repo.update_all(from(u in held, where: u.state in ["draft", "retiring"]),
      set: [state: "retired", draft_writer_token: nil, updated_at: now]
    )

    Arca.Repo.update_all(from(u in held, where: u.state == "committed"),
      set: [draft_writer_token: nil, updated_at: now]
    )

    :ok
  end

  # The removal's take of the lease: the unit's row — made if the unit
  # never had one, as a writer's registration makes it, so that bytes no
  # row names are removed under the same lease a first publication must
  # take — moves to `retiring` under the deleter's token in one
  # conditional update when its draft is nobody's, is a writer's that
  # cannot be running (`gone_holder/3`) or its holder's token has
  # outlived the lifetime, whatever its state: a retired row too, since
  # what an earlier removal left behind is cleared under the lease as
  # well. A live token is another writer's — a commit staging or
  # finishing, or a removal under way — and refuses.
  defp retire_row(actor, athanor, root, unit_key, token) do
    now = Arca.ServerMetaStorage.now!()
    ensure_row(athanor, root, unit_key, now)
    gone = gone_holder(actor, fetch(athanor, root, unit_key), token)

    takeable =
      from(u in by_key(where_athanor(StorageUnit, athanor), root, unit_key),
        where:
          is_nil(u.draft_writer_token) or u.draft_writer_token in ^List.wrap(gone) or
            u.updated_at < ^expiry(now)
      )

    case Arca.Repo.update_all(takeable,
           set: [state: "retiring", draft_writer_token: token, updated_at: now]
         ) do
      {1, _} -> :retiring
      {0, _} -> :unit_busy
    end
  end

  defp committed_under(athanor, root) do
    from(u in where_athanor(StorageUnit, athanor),
      where: u.root == ^root and u.state == "committed"
    )
    |> Arca.Repo.all()
    |> Map.new(&{&1.unit_key, &1})
  end

  # ---------------------------------------------------------------------------
  # The commit transaction
  # ---------------------------------------------------------------------------

  # The pointer move, the journal row and the projection generation share
  # one transaction, so none exists without the others. The writer is
  # verified first — its slot, and an attempt's claim row held — under the
  # transaction's write lock, so a writer that lost either moves no
  # pointer and a takeover cannot land between the check and the move.
  # The compare is the update's own WHERE: no read-then-write window. The
  # unit row is updated before the root's epoch is raised — the order
  # every storage writer keeps — and the root and key the generation is
  # stamped on are the row's, never the caller's struct's. The change is announced
  # once it has committed.
  defp move_pointer(
         actor,
         athanor,
         %StorageUnit{id: id},
         expected_revision,
         writer_token,
         identity,
         {writer, verify}
       ) do
    now = Arca.ServerMetaStorage.now!()

    Arca.Repo.locking_transaction(fn ->
      unless writes?(actor, writer), do: Arca.Repo.rollback(:not_owner)
      verify!(verify)

      case swap(athanor, id, expected_revision, writer_token, identity, now) do
        [{root, unit_key}] ->
          append_journal!(athanor, id, expected_revision, identity, now)

          generation =
            StorageProjectionRoots.advance!(actor, root, %{
              unit_key: unit_key,
              ready: false,
              tombstone: false,
              source_revision: identity.new_revision
            })

          {root, generation}

        [] ->
          Arca.Repo.rollback(refusal(athanor, id, expected_revision))
      end
    end)
    |> case do
      {:ok, {root, generation}} ->
        StorageProjectionChanges.announce(actor.instance, athanor, root, generation, false)
        {:committed, generation}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp swap(athanor, id, expected_revision, writer_token, identity, now) do
    held =
      from(u in where_athanor(StorageUnit, athanor),
        where:
          u.id == ^id and u.state in ["draft", "committed"] and
            u.draft_writer_token == ^writer_token
      )

    at_expected =
      if is_nil(expected_revision),
        do: from(u in held, where: is_nil(u.current_revision)),
        else: from(u in held, where: u.current_revision == ^expected_revision)

    # The token stays: the writer holds the unit until `release_served/4`,
    # so nothing lands between its commit and its release.
    {_moved, keys} =
      Arca.Repo.update_all(from(u in at_expected, select: {u.root, u.unit_key}),
        set: [
          state: "committed",
          current_revision: identity.new_revision,
          updated_at: now
        ]
      )

    keys
  end

  # The higher owner's check, asked under the commit's write lock.
  defp verify!(nil), do: :ok

  defp verify!(verify) when is_function(verify, 0) do
    case verify.() do
      :ok -> :ok
      {:error, reason} -> Arca.Repo.rollback(reason)
      other -> Arca.Repo.rollback(other)
    end
  end

  defp append_journal!(athanor, id, expected_revision, identity, now) do
    %StorageCommit{}
    |> StorageCommit.changeset(%{
      id: Prima.UUID7.generate_id("cmt"),
      athanor_id: athanor,
      storage_unit_id: id,
      prior_revision: expected_revision,
      new_revision: identity.new_revision,
      content_identity: identity.content_identity,
      commit_identity: identity.commit_identity,
      committed_at: now
    })
    |> Arca.Repo.insert!()
  end

  # Why the swap matched no row. The pointer is judged before the token:
  # a writer whose expected revision is gone lost to a commit, whoever
  # holds the draft now.
  defp refusal(athanor, id, expected_revision) do
    case Arca.Repo.one(from(u in where_athanor(StorageUnit, athanor), where: u.id == ^id)) do
      nil -> :missing_unit
      %StorageUnit{state: gone} when gone in ["retired", "retiring"] -> :missing_unit
      %StorageUnit{current_revision: ^expected_revision} -> :stale_writer
      %StorageUnit{} -> :stale_revision
    end
  end
end
