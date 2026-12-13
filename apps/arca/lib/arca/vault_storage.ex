# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.VaultStorage do
  @moduledoc """
  Persistence mechanics for vault entries. Sealing, binding-digest
  derivation and every access decision live in the `Sanctum.*` layer —
  `sealed_payload` arrives encrypted and leaves encrypted.

  Every function takes the actor first and works on the actor's athanor;
  an actor whose athanor is not a resolved id is refused
  (`{:error, :no_athanor}`) before any query, and a `%Sanctum.Context{}` or
  a bare athanor id matches no clause at all.

  `nil` and `""` are both unresolved and both refused. An empty athanor is
  not a narrower tenant: it would filter on `athanor_id == ""`, match
  nothing and answer an ordinary empty result, which is how "no tenant was
  resolved" turns into "there is no such credential" — the two answers this
  module exists to keep apart.

  ## The tenant is the actor's, never the row's

  What comes back is a plain map (`t:entry/0`) that carries no
  `athanor_id`. The column exists and every filter here uses it, but it is
  not readable back out, so a caller cannot take the tenant from a row it
  holds and hand it to the next call: an entry id learned in one athanor
  resolves to nothing in another, and nothing on the answer would let a
  caller widen itself back to the row's own athanor. `put/2` refuses an
  `:athanor_id` in its attributes for the same reason — the tenant is the
  actor's to supply.

  ## What crosses the boundary

  Ciphertext, and no Ecto struct or changeset. `sealed_payload` is opaque
  bytes on the way in and on the way out; no argument or result here has
  ever held a decrypted credential, and keeping it that way is what stops
  one reaching a log line, a crash report or a retained payload through a
  module below the security boundary.

  ## Transactions

  Two functions own every indivisible write, so no caller assembles one
  out of a sequence. `move_binding/4` is the binding compare-and-set.
  `commit_payload/3` is a material write with the status flip and the
  binding move that belong to it, which is the shape of an operator
  rotation and of an OAuth grant commit alike. A rotation that moves no
  binding leaves the entry's shares as they are.
  `put/3` inserts an entry
  and, when the athanor names no default for its provider yet, makes it
  that provider's default (`Arca.VaultDefaults`) in the same transaction;
  `tombstone/2` erases the material and removes any default naming the
  entry in one.

  ## Shares

  An entry offered through shares (`Arca.Shares`) carries them with it.
  A binding move leaves the shares as they are. While an active share
  names the entry, a move to disclosure is
  refused `{:error, {:shared, entry_id}}` and a move to a destination
  that names no methods or no paths
  `{:error, {:shared_destination_incomplete, entry_id}}`, each under the
  entry's lock with nothing written, since a shared entry is used
  attach-only and goes only to named methods and paths. A revoke
  (`set_status/3` to `revoked`) and a tombstone revoke every share of the
  entry in the same transaction, each taking the entry's row before the
  shares.

  Each answers the shares its cascade reached, so the caller announces
  them once it committed: a binding move the active shares it carried
  (`rebound_share_ids`), a revoke and a tombstone the shares they
  revoked, each by its id and the audience it held as the cascade revoked
  it (`revoked_shares`, `Arca.Shares.ended/0`), and the entry's name as
  the write found its row (`name`).

  ## Where the material may go

  Every entry names its `destination`, `Prima.Destination`'s JCS text,
  and whether it is `attach_only`; `put/3` refuses an entry without a
  destination, or with one that is not a destination's canonical text,
  and `move_binding/4` holds a moved destination to the same rule. An
  OAuth entry's endpoints are fixed when it is created: a binding move
  naming them is refused `:endpoints_immutable`.

  ## A delete or revoke is never written back

  A payload write (`rotate_payload/4`, `commit_payload/3`) lands only on an
  `active` row at the revision the caller read. So an OAuth refresh whose
  provider call was in flight when the entry was deleted or revoked never
  writes sealed material back into it: the compare-and-set updates
  nothing, the row is read once, and a row that is no longer active
  answers `{:error, {:entry_unavailable, status}}` (a row still active at
  another revision answers `{:error, :payload_conflict}`).

  The decisions those transactions carry out — which digest, which status,
  which ciphertext — are all made by the caller before the transaction
  opens, so nothing inside one waits on an answer from above and no
  caller needs a way to abort one. What is left inside is a precondition
  expressed as data: a digest or a revision the row must still read. Arca
  checks it and rolls its own transaction back when the row has moved on.
  """

  import Ecto.Query

  alias Arca.Schemas.VaultEntry

  @typedoc """
  A vault entry as callers see it: the metadata, the binding columns and
  the sealed bytes. Deliberately no `athanor_id` — see the module doc.
  """
  @type entry :: %{
          id: String.t(),
          name: String.t(),
          kind: String.t(),
          provider_hint: String.t(),
          field_names: String.t(),
          binding_digest: String.t() | nil,
          oauth_endpoints: String.t() | nil,
          oauth_scopes: String.t() | nil,
          destination: String.t(),
          attach_only: boolean(),
          status: String.t(),
          payload_rev: non_neg_integer(),
          sealed_payload: binary() | nil,
          last_used_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @typedoc "The binding move, or nothing to move."
  @type rebind :: %{from_digest: String.t() | nil, changes: map()}

  @typedoc "What `commit_payload/3` is asked to write, all of it decided by the caller."
  @type payload_plan :: %{
          expected_rev: non_neg_integer(),
          field_names: String.t(),
          sealed_payload: binary(),
          status: String.t() | nil,
          rebind: rebind() | nil
        }

  @typedoc "What a binding move did: the active shares of the entry it carried."
  @type moved :: %{rebound_share_ids: [String.t()]}

  @typedoc """
  What a status write or a tombstone took: the shares of the entry it
  revoked, and the entry's `name` as the write found its row.
  """
  @type ended :: %{revoked_shares: [Arca.Shares.ended()], name: String.t()}

  @type refusal :: {:error, :no_athanor | :database_error | :instance_closed}

  # What a binding move may write. `oauth_endpoints` is not among them: an
  # OAuth entry's endpoints are fixed when it is created.
  @binding_keys [:field_names, :oauth_scopes, :destination, :attach_only, :binding_digest]

  # A tenant this module will act for. Written once so no head can drift
  # into accepting `""`, which reads as a tenant, filters as a tenant and
  # answers like an empty athanor rather than like the refusal it is.
  defguardp resolved(athanor_id) when is_binary(athanor_id) and athanor_id != ""

  @doc """
  Insert an entry for the actor's athanor.

  `attrs` carries the row's own fields; the tenant is the actor's and an
  `:athanor_id` among the attributes is an `ArgumentError`, not a quiet
  override — a caller that thought it was choosing the tenant must find
  out here rather than write someone else's row.

  `attrs` must carry the entry's `destination`, `Prima.Destination`'s
  canonical JCS text: one absent is `{:error, :destination_required}` and
  one that is not a destination's canonical text
  `{:error, {:invalid_destination, reason}}`, before anything is written.
  `attach_only` defaults to true. When the athanor names no default for
  the entry's provider (`provider_hint`, never the empty one), the entry
  becomes it in the same transaction.

  `opts` may name the issuance the entry is written under (`lock:` and
  `verify:`, `Arca.SecurityTransitions.Issuance.held/3`): the row is then
  inserted in that transaction, once the caller's standing rows are
  locked and its policy agrees, and a refusal writes nothing. Either way
  it is written only by a server that still owns its slot, and a stale
  server writes nothing (`{:error, :not_owner}`).
  """
  @spec put(Prima.Actor.t(), map(), keyword()) ::
          {:ok, entry()}
          | {:error, :name_taken | :destination_required | {:invalid_destination, term()}}
          | refusal()
          | {:error, term()}
  def put(actor, attrs, opts \\ [])

  def put(%Prima.Actor{athanor_id: athanor_id} = actor, attrs, opts)
      when resolved(athanor_id) and is_map(attrs) and is_list(opts) do
    if Map.has_key?(attrs, :athanor_id) or Map.has_key?(attrs, "athanor_id") do
      raise ArgumentError,
            "Arca.VaultStorage.put/2: the tenant comes from the actor; " <>
              "drop :athanor_id from the attributes"
    end

    with :ok <- destination_attr(attrs) do
      Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.put", fn ->
        Arca.SecurityTransitions.Issuance.held(actor.instance, opts, fn ->
          transact(fn -> insert(actor, attrs) end)
        end)
      end)
    end
  end

  def put(%Prima.Actor{}, attrs, opts) when is_map(attrs) and is_list(opts),
    do: {:error, :no_athanor}

  defp insert(%Prima.Actor{athanor_id: athanor_id} = actor, attrs) do
    row =
      attrs
      |> Map.put(:athanor_id, athanor_id)
      |> Map.put_new(:id, Prima.UUID7.generate_id("vlt"))

    # Through a changeset carrying the living-name index, so a race on
    # the name answers `{:error, :name_taken}` like the pre-check does.
    # A bare `struct |> insert` declares no constraint, so a violation
    # raised `Ecto.ConstraintError` — which `db_errors()` deliberately
    # does not rescue — straight past this wrapper.
    #
    # SQLite names no violated index: ecto_sqlite3 derives a name from
    # the columns SQLite names in its error text
    # (`vault_entries_athanor_id_name_index`). Declaring only the index's
    # own name leaves the race the changeset exists to catch raising
    # `Ecto.ConstraintError`.
    %VaultEntry{}
    |> Ecto.Changeset.change(row)
    |> Ecto.Changeset.unique_constraint([:athanor_id, :name],
      name: :vault_entries_athanor_id_name_index
    )
    |> Arca.Repo.insert()
    |> case do
      {:ok, inserted} ->
        :ok = Arca.VaultDefaults.put_new!(actor, inserted.provider_hint, inserted.id)
        {:ok, view(inserted)}

      # The changeset never leaves: a caller below the security boundary
      # answering with an Ecto struct would put the sealed payload into
      # every inspect of the refusal.
      {:error, %Ecto.Changeset{}} ->
        {:error, :name_taken}
    end
  end

  # A row's destination is a destination's canonical text, never absent
  # and never a near spelling: the binding digest covers these bytes.
  defp destination_attr(attrs) do
    case Map.get(attrs, :destination, Map.get(attrs, "destination")) do
      nil -> {:error, :destination_required}
      text -> canonical_destination(text)
    end
  end

  defp canonical_destination(text) when is_binary(text) do
    with {:ok, map} <- decode_destination(text),
         {:ok, destination} <- Prima.Destination.from_map(map) do
      if Prima.Destination.canonical(destination) == text,
        do: :ok,
        else: {:error, {:invalid_destination, :not_canonical}}
    else
      {:error, {:invalid_destination, reason}} -> {:error, {:invalid_destination, reason}}
      {:error, reason} -> {:error, {:invalid_destination, reason}}
    end
  end

  defp canonical_destination(_other), do: {:error, {:invalid_destination, :not_text}}

  defp decode_destination(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :not_json}
    end
  end

  @doc "The entry with this id in the actor's athanor."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, entry()} | {:error, :not_found} | refusal()
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when resolved(athanor_id) and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.get", fn ->
      # Not found and belongs-to-another-athanor are deliberately the same
      # answer: a distinct error would tell a caller that an id it guessed
      # exists somewhere else.
      case Arca.Repo.get_by(VaultEntry, id: id, athanor_id: athanor_id) do
        nil -> {:error, :not_found}
        row -> {:ok, view(row)}
      end
    end)
  end

  def get(%Prima.Actor{}, id) when is_binary(id), do: {:error, :no_athanor}

  @doc "The living entry with this name in the actor's athanor, if any."
  @spec get_by_name(Prima.Actor.t(), String.t()) ::
          {:ok, entry()} | {:error, :not_found} | refusal()
  def get_by_name(%Prima.Actor{athanor_id: athanor_id} = actor, name)
      when resolved(athanor_id) and is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.get_by_name", fn ->
      row =
        from(v in VaultEntry, where: v.name == ^name and v.status != "tombstoned")
        |> Arca.QueryHelpers.where_athanor(athanor_id)
        |> Arca.Repo.one()

      case row do
        nil -> {:error, :not_found}
        entry -> {:ok, view(entry)}
      end
    end)
  end

  def get_by_name(%Prima.Actor{}, name) when is_binary(name),
    do: {:error, :no_athanor}

  @doc "Living entries in the actor's athanor: every one not tombstoned."
  @spec list(Prima.Actor.t()) :: {:ok, [entry()]} | refusal()
  def list(%Prima.Actor{athanor_id: athanor_id} = actor) when resolved(athanor_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.list", fn ->
      query =
        from(v in VaultEntry, where: v.status != "tombstoned", order_by: v.name)
        |> Arca.QueryHelpers.where_athanor(athanor_id)

      {:ok, Enum.map(Arca.Repo.all(query), &view/1)}
    end)
  end

  def list(%Prima.Actor{}), do: {:error, :no_athanor}

  @doc "Update the mutable label. Everything else has its own verb."
  @spec update_meta(Prima.Actor.t(), String.t(), %{name: String.t()}) ::
          :ok | {:error, :not_found} | refusal()
  def update_meta(%Prima.Actor{athanor_id: athanor_id} = actor, id, %{name: name})
      when resolved(athanor_id) and is_binary(id) and is_binary(name) and name != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.update_meta", fn ->
      write(athanor_id, id, name: name, updated_at: now())
    end)
  end

  def update_meta(%Prima.Actor{}, id, %{name: name})
      when is_binary(id) and is_binary(name) and name != "",
      do: {:error, :no_athanor}

  @doc """
  Set the entry's status, as a transition from the statuses that may reach
  it: `revoked` from `active`, `needs_reauth` or `revoked`; `needs_reauth`
  and `active` from `active` or `needs_reauth`. A `tombstoned` or
  `revoked` row never comes back through here: the write is conditional on
  the row's current status, and a row in any other status is refused
  `{:error, {:entry_unavailable, status}}` with nothing written. Any other
  target status is `{:error, {:invalid_status, status}}`; a tombstone is
  `tombstone/2`. Answers the shares of the entry a revoke revoked in the
  same transaction, none for any other status.
  """
  @spec set_status(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, ended()}
          | {:error, :not_found | {:entry_unavailable, String.t()} | {:invalid_status, term()}}
          | refusal()
  def set_status(%Prima.Actor{athanor_id: athanor_id} = actor, id, status)
      when resolved(athanor_id) and is_binary(id) and is_binary(status) do
    case Arca.StatusTransitions.from(:credentials, status) do
      {:ok, from} ->
        Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.set_status", fn ->
          query =
            from(v in VaultEntry, where: v.id == ^id and v.status in ^from)
            |> Arca.QueryHelpers.where_athanor(athanor_id)

          transact(fn ->
            case Arca.Repo.update_all(query, set: [status: status, updated_at: now()]) do
              {1, _} -> ended(actor, id, status)
              {0, _} -> refused_status(athanor_id, id)
            end
          end)
        end)

      :error ->
        {:error, {:invalid_status, status}}
    end
  end

  def set_status(%Prima.Actor{}, id, status)
      when is_binary(id) and is_binary(status),
      do: {:error, :no_athanor}

  @doc """
  Tombstone an entry: status flip and material erasure in one update,
  with every default naming the entry removed and every share of it
  revoked in the same transaction, answering the shares it revoked.
  The partial unique index ignores tombstoned rows, so the name is
  immediately reusable.
  """
  @spec tombstone(Prima.Actor.t(), String.t()) ::
          {:ok, ended()} | {:error, :not_found} | refusal()
  def tombstone(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when resolved(athanor_id) and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.tombstone", fn ->
      transact(fn ->
        with :ok <-
               write(athanor_id, id, status: "tombstoned", sealed_payload: nil, updated_at: now()),
             :ok <- Arca.VaultDefaults.drop_entry!(actor, id) do
          ended(actor, id, "tombstoned")
        end
      end)
    end)
  end

  def tombstone(%Prima.Actor{}, id) when is_binary(id), do: {:error, :no_athanor}

  @doc """
  Move a living entry's binding from the digest it was read at, as ONE
  transaction.

  `changes` carries the binding columns (`field_names`, `oauth_scopes`,
  `destination`, `attach_only`) and the recomputed `binding_digest`;
  `provider_hint` is absent by design — it sits in the AEAD AAD and is
  immutable per row — and so are the OAuth endpoints, fixed when the entry
  was created: `changes` naming `oauth_endpoints` is refused
  `{:error, :endpoints_immutable}` and a `destination` that is not a
  destination's canonical text `{:error, {:invalid_destination, reason}}`,
  each before anything is written. The write lands only while the row's
  `binding_digest` still reads `from_digest`. A move to disclosure (`attach_only: false`)
  of an entry an active share names is `{:error, {:shared, id}}`, and a
  move of one to a destination without methods or paths
  `{:error, {:shared_destination_incomplete, id}}`.

  `{:error, :binding_moved}` when another change landed first or the entry
  is gone; the caller re-reads and recomputes. The answer on success is
  the active shares it carried (`t:moved/0`).

  `verify:` (optional) is the caller's check, run as the transaction's
  first step, before the compare-and-set: it answers `:ok`, or
  `{:error, reason}`, which rolls the transaction back and is answered.
  A widening rebind spends its confirmation there, so the proof and the
  move commit together, and a move that loses its compare-and-set rolls
  the proof's consumption back with it.
  """
  @spec move_binding(Prima.Actor.t(), String.t(), String.t() | nil, map(), keyword()) ::
          {:ok, moved()}
          | {:error, :binding_moved | :endpoints_immutable | {:invalid_destination, term()}}
          | {:error, term()}
          | refusal()
  def move_binding(actor, id, from_digest, changes, opts \\ [])

  def move_binding(%Prima.Actor{athanor_id: athanor_id} = actor, id, from_digest, changes, opts)
      when resolved(athanor_id) and is_binary(id) and is_map(changes) and
             (is_binary(from_digest) or is_nil(from_digest)) and is_list(opts) do
    verify = Keyword.get(opts, :verify, fn -> :ok end)

    with :ok <- movable(changes) do
      Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.move_binding", fn ->
        transact(fn ->
          with :ok <- verify.() do
            rebind(actor, id, %{from_digest: from_digest, changes: changes})
          end
        end)
      end)
    end
  end

  def move_binding(%Prima.Actor{}, id, from_digest, changes, opts)
      when is_binary(id) and is_map(changes) and
             (is_binary(from_digest) or is_nil(from_digest)) and is_list(opts),
      do: {:error, :no_athanor}

  @doc """
  Replace the sealed payload iff the row is `active` and `payload_rev`
  still equals `expected_rev` (compare-and-swap). The winning writer bumps
  the revision; a loser gets `{:error, :payload_conflict}` and must
  re-read, and a row no longer active (deleted or revoked while the
  caller held its read) `{:error, {:entry_unavailable, status}}`, with
  nothing written.

  This is the bare compare-and-set, for the OAuth refresh write-back,
  which holds no other write and must hold no transaction across the
  provider's HTTP call. A material write that carries a status flip or a
  binding move with it goes through `commit_payload/3`.
  """
  @spec rotate_payload(Prima.Actor.t(), String.t(), non_neg_integer(), binary()) ::
          :ok | {:error, :payload_conflict | {:entry_unavailable, String.t()}} | refusal()
  def rotate_payload(%Prima.Actor{athanor_id: athanor_id} = actor, id, expected_rev, sealed)
      when resolved(athanor_id) and is_binary(id) and is_integer(expected_rev) and
             expected_rev >= 0 and is_binary(sealed) do
    Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.rotate_payload", fn ->
      cas_payload(athanor_id, id, expected_rev, sealed)
    end)
  end

  def rotate_payload(%Prima.Actor{}, id, expected_rev, sealed)
      when is_binary(id) and is_integer(expected_rev) and expected_rev >= 0 and is_binary(sealed),
      do: {:error, :no_athanor}

  @doc """
  Write a new sealed payload, with the status flip and the binding move
  that belong to it, as ONE transaction.

  Both classes of material write come through here — an operator rotation,
  which replaces the material and may clear `needs_reauth`, and an OAuth
  grant commit, which may also move the binding the grant was issued
  against. They are one function because they are one guarantee: an entry
  is at its previous version or at its next one, never between. A rotate
  that fails part-way leaves nothing behind it.

  `plan`:

    * `:expected_rev` — the `payload_rev` the caller read; the write lands
      only while the row still reads it, and only on a row that is
      `active` once the status flip below has run.
    * `:field_names` — the stored field list the material was decided
      over, as the caller read it. The transaction's first read compares
      it, as a set of names, with the row's list under the store's write
      lock, so a rebind that changed the fields after the caller's read
      refuses the commit `{:error, :field_names_changed}` with nothing
      written, one that only reordered them does not, and one that
      starts later waits for the commit.
    * `:sealed_payload` — the ciphertext to store.
    * `:status` — `"active"`, to reactivate an entry the caller read at
      `needs_reauth`, or `nil`. It is written only as `needs_reauth` →
      `active`, and an `active` row stays as it is; any other status is
      refused `{:error, {:invalid_status, status}}` before anything is
      written.
    * `:rebind` — `nil`, or `move_binding/4`'s digest and changes as a map (`t:rebind/0`).

  The answer on success is the new `payload_rev` with what the binding
  move did (`t:moved/0`), nothing when the plan moves none: a rotation
  that moves no binding leaves the entry's shares as they are.

  A row that is `tombstoned` or `revoked` is refused
  `{:error, {:entry_unavailable, status}}` before anything is written: a
  delete or a revoke that landed between the caller's read and this
  commit is never undone, and no material is written into it.

  The payload compare-and-set goes LAST. Inside one transaction the order
  of the writes is invisible to every other reader; what it decides is
  which writes a failure has to undo. The payload CAS is the step that
  loses a race, so putting it last means a lost race undoes the status
  flip and the binding move with it, and never the reverse.

  `opts` may name the issuance the material is written under (`lock:` and
  `verify:`, `Arca.SecurityTransitions.Issuance.held/3`): the writes then
  run in that transaction, once the caller's standing rows are locked and
  its policy agrees, and a refusal writes none of them. Either way they
  are written only by a server that still owns its slot, and a stale
  server writes none of them (`{:error, :not_owner}`).
  """
  @spec commit_payload(Prima.Actor.t(), String.t(), payload_plan(), keyword()) ::
          {:ok,
           %{
             payload_rev: non_neg_integer(),
             rebound_share_ids: [String.t()]
           }}
          | {:error,
             :payload_conflict
             | :field_names_changed
             | :binding_moved
             | :endpoints_immutable
             | {:entry_unavailable, String.t()}
             | {:invalid_status, String.t()}
             | {:invalid_destination, term()}}
          | refusal()
          | {:error, term()}
  def commit_payload(actor, id, plan, opts \\ [])

  def commit_payload(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        id,
        %{
          expected_rev: expected_rev,
          field_names: field_names,
          sealed_payload: sealed,
          status: status,
          rebind: rebind
        },
        opts
      )
      when resolved(athanor_id) and is_binary(id) and is_integer(expected_rev) and
             expected_rev >= 0 and is_binary(field_names) and is_binary(sealed) and
             (is_binary(status) or is_nil(status)) and (is_map(rebind) or is_nil(rebind)) and
             is_list(opts) do
    commit = fn ->
      with :ok <- still_living(athanor_id, id, field_names),
           :ok <- maybe_status(athanor_id, id, status),
           {:ok, moved} <- maybe_rebind(actor, id, rebind),
           :ok <- cas_payload(athanor_id, id, expected_rev, sealed) do
        {:ok, Map.put(moved, :payload_rev, expected_rev + 1)}
      end
    end

    with :ok <- plan_status(status),
         :ok <- movable_plan(rebind) do
      Arca.Repo.Errors.on_file(actor, "Arca.VaultStorage.commit_payload", fn ->
        Arca.SecurityTransitions.Issuance.held(actor.instance, opts, commit)
      end)
    end
  end

  def commit_payload(
        %Prima.Actor{},
        id,
        %{
          expected_rev: expected_rev,
          field_names: field_names,
          sealed_payload: sealed,
          status: status,
          rebind: rebind
        },
        opts
      )
      when is_binary(id) and is_integer(expected_rev) and expected_rev >= 0 and
             is_binary(field_names) and is_binary(sealed) and
             (is_binary(status) or is_nil(status)) and
             (is_map(rebind) or is_nil(rebind)) and is_list(opts),
      do: {:error, :no_athanor}

  @doc "Mark an entry read now — bookkeeping, written behind by `Arca.RecordSink`."
  @spec touch_last_used(Prima.Actor.t(), String.t()) :: :ok | {:error, :no_athanor}
  def touch_last_used(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when resolved(athanor_id) and is_binary(id) do
    Arca.RecordSink.enqueue(actor.instance, {:vault_touch, athanor_id, id})
  end

  def touch_last_used(%Prima.Actor{}, id) when is_binary(id),
    do: {:error, :no_athanor}

  # ---------------------------------------------------------------------------
  # Internal
  # ---------------------------------------------------------------------------

  # The row minus its tenant. The column is what every query filters on and
  # what the AEAD binds; it is not an answer, because a caller that read it
  # back could use a row it already holds to name the tenant of its next
  # call — which is the one thing the actor is here to decide.
  defp view(%VaultEntry{} = row) do
    %{
      id: row.id,
      name: row.name,
      kind: row.kind,
      provider_hint: row.provider_hint,
      field_names: row.field_names,
      binding_digest: row.binding_digest,
      oauth_endpoints: row.oauth_endpoints,
      oauth_scopes: row.oauth_scopes,
      destination: row.destination,
      attach_only: row.attach_only,
      status: row.status,
      payload_rev: row.payload_rev,
      sealed_payload: row.sealed_payload,
      last_used_at: row.last_used_at,
      inserted_at: row.inserted_at,
      updated_at: row.updated_at
    }
  end

  # `Arca.Repo.transaction/1` answers `{:ok, value}`; the statements here
  # answer `:ok`/`{:ok, value}`/`{:error, reason}` already, so a refusal is
  # rolled back and handed straight back to the caller with its own word.
  defp transact(fun) do
    case Arca.Repo.transaction(fn ->
           case fun.() do
             {:error, reason} -> Arca.Repo.rollback(reason)
             other -> other
           end
         end) do
      {:ok, {:ok, value}} -> {:ok, value}
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A plan's status only reactivates an entry.
  defp plan_status(nil), do: :ok
  defp plan_status("active"), do: :ok
  defp plan_status(status), do: {:error, {:invalid_status, status}}

  # A delete or a revoke that landed after the caller's read is never
  # undone: such a row is refused before anything is written, and so is a
  # living row whose field list is no longer, as a set, the one the
  # material was decided over (`:field_names_changed`). The transaction
  # holds the store's write lock from its start (`Arca.Repo`), so a rebind
  # cannot land between this read and the writes below. An absent row is
  # left to those writes, which say so in their own words.
  defp still_living(athanor_id, id, field_names) do
    row =
      from(v in VaultEntry, where: v.id == ^id, select: {v.status, v.field_names})
      |> Arca.QueryHelpers.where_athanor(athanor_id)
      |> Arca.Repo.one()

    case row do
      nil ->
        :ok

      {status, _fields} when status in ["tombstoned", "revoked"] ->
        {:error, {:entry_unavailable, status}}

      {_living, stored} ->
        case {field_set(stored), field_set(field_names)} do
          {%MapSet{} = same, same} -> :ok
          _changed_or_unread -> {:error, :field_names_changed}
        end
    end
  end

  # A stored field list as a set of names; one that does not read as a
  # list of names is no set, and matches nothing.
  defp field_set(text) do
    case Jason.decode(text) do
      {:ok, names} when is_list(names) -> MapSet.new(names)
      _unread -> :unread
    end
  end

  # `needs_reauth` → `active`, by a conditional write: an `active` row
  # stays as it is, and a row that left both since the read above is
  # refused rather than flipped back.
  defp maybe_status(_athanor_id, _id, nil), do: :ok

  defp maybe_status(athanor_id, id, "active") do
    query =
      from(v in VaultEntry, where: v.id == ^id and v.status == "needs_reauth")
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    case Arca.Repo.update_all(query, set: [status: "active", updated_at: now()]) do
      {1, _} ->
        :ok

      {0, _} ->
        case current_status(athanor_id, id) do
          "active" -> :ok
          nil -> {:error, :not_found}
          status -> {:error, {:entry_unavailable, status}}
        end
    end
  end

  defp current_status(athanor_id, id) do
    from(v in VaultEntry, where: v.id == ^id, select: v.status)
    |> Arca.QueryHelpers.where_athanor(athanor_id)
    |> Arca.Repo.one()
  end

  defp maybe_rebind(_actor, _id, nil), do: {:ok, %{rebound_share_ids: []}}

  defp maybe_rebind(actor, id, %{} = rebind), do: rebind(actor, id, rebind)

  # What a binding move may not carry, refused before any write: the OAuth
  # endpoints, fixed at creation, and a destination that is not a
  # destination's canonical text.
  defp movable(changes) do
    cond do
      Map.has_key?(changes, :oauth_endpoints) -> {:error, :endpoints_immutable}
      Map.has_key?(changes, :destination) -> canonical_destination(changes.destination)
      true -> :ok
    end
  end

  defp movable_plan(nil), do: :ok
  defp movable_plan(%{changes: changes}) when is_map(changes), do: movable(changes)

  # The compare-and-set. Callers reach it through `move_binding/4` or
  # `commit_payload/3`, both of which are already inside a transaction.
  # The entry is held by the compare-and-set's write from here on, so a
  # share created against it waits and reads the moved row, and the shares
  # read next are the ones the move carries.
  defp rebind(%Prima.Actor{athanor_id: athanor_id}, id, %{
         from_digest: from_digest,
         changes: changes
       }) do
    with :ok <- cas_binding(athanor_id, id, from_digest, changes),
         share_ids = active_shares(athanor_id, id),
         :ok <- shareable_while_shared(id, changes, share_ids) do
      {:ok, %{rebound_share_ids: share_ids}}
    end
  end

  # The entry's active shares, held shared after the entry: a share's
  # revoke, which takes the row exclusive, is waited for or waits.
  defp active_shares(athanor_id, id) do
    from(s in Arca.Schemas.Share,
      where: s.vault_entry_id == ^id and s.status == "active",
      order_by: s.id,
      select: s.id
    )
    |> Arca.QueryHelpers.where_athanor(athanor_id)
    |> Arca.Repo.all()
  end

  # A move of an entry an active share names keeps it shareable: used
  # attach-only, to a destination that names its methods and paths
  # (`Arca.Shares.destination_complete?/1`).
  defp shareable_while_shared(_id, _changes, []), do: :ok
  defp shareable_while_shared(id, %{attach_only: false}, _share_ids), do: {:error, {:shared, id}}

  defp shareable_while_shared(id, %{destination: destination}, _share_ids) do
    if Arca.Shares.destination_complete?(destination),
      do: :ok,
      else: {:error, {:shared_destination_incomplete, id}}
  end

  defp shareable_while_shared(_id, _changes, _share_ids), do: :ok

  # A revoke or a tombstone that landed: every share of the entry is
  # revoked, under the entry's row it holds.
  defp ended(actor, id, status) when status in ["revoked", "tombstoned"] do
    with {:ok, %{shares: shares}} <- Arca.Shares.revoke_by_entry(actor, id),
         do: {:ok, %{revoked_shares: shares, name: name_written(actor.athanor_id, id)}}
  end

  defp ended(actor, id, _status),
    do: {:ok, %{revoked_shares: [], name: name_written(actor.athanor_id, id)}}

  # The entry's name as the write that just landed holds its row: read in
  # the same transaction, after the write took the row, so a rename that
  # committed before the write is the name answered.
  defp name_written(athanor_id, id) do
    from(v in VaultEntry, where: v.id == ^id, select: v.name)
    |> Arca.QueryHelpers.where_athanor(athanor_id)
    |> Arca.Repo.one()
  end

  defp cas_binding(athanor_id, id, from_digest, changes) do
    set =
      changes
      |> Map.take(@binding_keys)
      |> Map.to_list()
      |> Keyword.put(:updated_at, now())

    query =
      from(v in VaultEntry, where: v.id == ^id and v.status != "tombstoned")
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    query =
      if is_nil(from_digest),
        do: from(v in query, where: is_nil(v.binding_digest)),
        else: from(v in query, where: v.binding_digest == ^from_digest)

    case Arca.Repo.update_all(query, set: set) do
      {1, _} -> :ok
      {0, _} -> {:error, :binding_moved}
    end
  end

  # Material lands only on an active row at the revision the caller read.
  # When nothing lands the row is read once to say why: one no longer
  # active (a delete or revoke that won the race) is unavailable, any
  # other moved on.
  defp cas_payload(athanor_id, id, expected_rev, sealed) do
    query =
      from(v in VaultEntry,
        where: v.id == ^id and v.payload_rev == ^expected_rev and v.status == "active"
      )
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    case Arca.Repo.update_all(query,
           set: [sealed_payload: sealed, payload_rev: expected_rev + 1, updated_at: now()]
         ) do
      {1, _} -> :ok
      {0, _} -> payload_refusal(athanor_id, id)
    end
  end

  defp payload_refusal(athanor_id, id) do
    case current_status(athanor_id, id) do
      nil -> {:error, :payload_conflict}
      "active" -> {:error, :payload_conflict}
      status -> {:error, {:entry_unavailable, status}}
    end
  end

  # Why a conditional status write landed nowhere: the row is absent, or
  # its status may not reach the one asked for.
  defp refused_status(athanor_id, id) do
    query =
      from(v in VaultEntry, where: v.id == ^id, select: v.status)
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    case Arca.Repo.one(query) do
      nil -> {:error, :not_found}
      current -> {:error, {:entry_unavailable, current}}
    end
  end

  defp write(athanor_id, id, set) do
    query =
      from(v in VaultEntry, where: v.id == ^id)
      |> Arca.QueryHelpers.where_athanor(athanor_id)

    case Arca.Repo.update_all(query, set: set) do
      {1, _} -> :ok
      {0, _} -> {:error, :not_found}
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
