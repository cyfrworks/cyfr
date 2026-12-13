# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.FrameCredentials do
  @moduledoc """
  The per-open frame credentials' rows (`Arca.Schemas.FrameCredential`):
  one row per frame a shell opened, whose `state` is the standing of the
  bearer the frame holds.
  `Sanctum.TinctureAuth` is the one caller above this layer; the rows are
  security rows no domain or surface names.

  ## States

  `active`, `suspended` or `revoked`. `suspend/2` and `resume/3` move
  between the first two; `revoke/2` ends a row from either, and nothing
  leaves `revoked`. `renew/3` moves an active row's deadline and not its
  state, and `resume/3` sets the deadline as it resumes. A standing
  transition revokes rows in its own transaction
  (`Arca.SecurityTransitions`). Each write raises `updated_at`, which is when a
  revoked row was retired; `Arca.Retention.FrameCredentials`
  removes revoked rows older than the athanor's value.

  ## Purposes

  A row's `purpose` is `live`, a frame that shows its tincture, or
  `validation`, a candidate version's hidden trial. A validation row is
  never suspended, resumed or renewed (`:validation`); it is spent once, by
  `consume/3`, which revokes it. A revoke treats both purposes alike.

  ## Ownership

  A mint, a resume, a renew and a consume each run in a locking
  transaction that checks the server still owns its slot
  (`Arca.ControlPlane.verify_held/1`) before it writes: a stale owner
  dispenses no credential, re-opens none, lengthens none and spends none,
  since an activation rests on the consume. A suspend
  and a revoke only narrow, and are never refused for ownership: a server
  that lost its slot may still close what it opened.

  Every function takes the actor first but `visiting?/3`, a visit's
  admission's read of one row by its id. An athanor actor reads and writes
  its own athanor's rows, and `get_by_frame_id/2` reads only its own
  person's among them. Rows are answered as plain maps (`Arca.Data`).
  """

  import Ecto.Query

  alias Arca.QueryHelpers
  alias Arca.Schemas.FrameCredential

  @required ~w(user_id publisher name version version_digest frame_id source_kind source_id deadline)a
  @optional ~w(purpose thread share_id)a

  @typedoc "A frame credential row, as a plain map."
  @type row :: %{
          id: String.t(),
          athanor_id: String.t(),
          user_id: String.t(),
          publisher: String.t(),
          name: String.t(),
          version: String.t(),
          version_digest: String.t(),
          frame_id: String.t(),
          source_kind: String.t(),
          source_id: String.t(),
          state: String.t(),
          purpose: String.t(),
          thread: String.t() | nil,
          share_id: String.t() | nil,
          deadline: DateTime.t(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @typedoc "What a validation row is spent for: the tincture version trialled and its digest."
  @type trialled :: %{
          reference: %{publisher: String.t(), name: String.t(), version: String.t()},
          version_digest: String.t()
        }

  @doc """
  Record the frame credential of a frame `attrs.frame_id` opened in the
  actor's athanor: `user_id`, the tincture version it opened (`publisher`,
  `name`, `version`) and its `version_digest`,
  `frame_id`, `source_kind` (`"session"` or `"api_key"`), `source_id` and
  `deadline`, each required; `purpose`, one of
  `Arca.Schemas.FrameCredential.purposes/0`, `"live"` when absent; and
  `thread`, the thread the frame draws, absent for a frame of no thread;
  and `share_id`, the tincture share a visit's frame was opened from,
  absent for every other frame. No later write moves the thread or the
  share. The row starts `active`.

  A frame of a shared thread is minted under the thread's lock, only
  while the person sits in it, it is open and its page is the version
  `version_digest` names: so a removal, a close or a page replaced
  either revokes the row with the thread's other frames or comes first
  and leaves nothing minted (`:not_found`). A visit's frame is minted
  only while its share admits its person (`Arca.Shares.admits?/2`), read
  in the mint's own transaction, which a revocation, an audience moved
  and a seat's end each take before they revoke the share's visits: so
  one of them either revokes the row with the share's other visits or
  comes first and leaves nothing minted (`:not_found`).

  Refused with `:no_athanor` for an actor that names none, `{:invalid,
  errors}` for a missing or malformed field, `:conflict` for a frame id
  the athanor already holds, `:not_found` for a shared thread's frame
  whose seat, open thread or page does not stand and for a visit's
  frame whose share does not admit its person, `:not_owner` on a
  server that does not own its slot, and `:database_error` when the
  store cannot answer.
  """
  @spec mint(Prima.Actor.t(), map()) ::
          {:ok, row()}
          | {:error,
             :no_athanor
             | :conflict
             | :not_found
             | :not_owner
             | :database_error
             | :instance_closed
             | {:invalid, map()}}
  # arca:db-raise-ok the insert runs inside `owned/3`, which rescues around its transaction.
  def mint(%Prima.Actor{athanor_id: athanor_id} = actor, attrs)
      when is_binary(athanor_id) and athanor_id != "" and is_map(attrs) do
    changeset =
      changeset(QueryHelpers.stamp_tenant!(actor, Map.take(attrs, @required ++ @optional)))

    if changeset.valid? do
      Arca.Repo.owned(actor.instance, "Arca.FrameCredentials.mint", fn ->
        with :ok <- drawn(changeset) do
          case Arca.Repo.insert(changeset) do
            {:ok, row} ->
              {:ok, row}

            {:error, %Ecto.Changeset{errors: errors} = changeset} ->
              conflict_or_invalid(errors, changeset)
          end
        end
      end)
    else
      {:error, Arca.Data.invalid(changeset)}
    end
  end

  def mint(%Prima.Actor{}, _attrs), do: {:error, :no_athanor}

  @doc "The row `id` in the actor's athanor, or `:not_found`."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def get(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.FrameCredentials.get", fn ->
      case FrameCredential
           |> QueryHelpers.where_tenant(actor)
           |> where([f], f.id == ^id)
           |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  The row of the frame `frame_id` in the actor's athanor, when it is the
  actor's person's, whatever its state, purpose or deadline: what it
  opens is the caller's to judge. Another person's row, another athanor's
  and an actor that names no person are each `:not_found`.
  """
  @spec get_by_frame_id(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def get_by_frame_id(%Prima.Actor{athanor_id: athanor_id, user_id: user_id} = actor, frame_id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(frame_id) do
    if is_binary(user_id) and user_id != "" do
      Arca.Repo.Errors.on_file(actor, "Arca.FrameCredentials.get_by_frame_id", fn ->
        case FrameCredential
             |> QueryHelpers.where_tenant(actor)
             |> where([f], f.frame_id == ^frame_id and f.user_id == ^user_id)
             |> Arca.Repo.one() do
          nil -> {:error, :not_found}
          row -> {:ok, row}
        end
      end)
      |> Arca.Data.project()
    else
      {:error, :not_found}
    end
  end

  def get_by_frame_id(%Prima.Actor{}, _frame_id), do: {:error, :no_athanor}

  @doc """
  Suspend an active row: the frame's bearer opens nothing until it is
  resumed. A suspended row answers as it is; a revoked one is `:revoked`,
  and a validation row, whatever its state, `:validation`, which changes
  nothing.
  """
  @spec suspend(Prima.Actor.t(), String.t()) ::
          {:ok, row()}
          | {:error,
             :not_found
             | :revoked
             | :validation
             | :no_athanor
             | :database_error
             | :instance_closed}
  def suspend(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.FrameCredentials.suspend", fn ->
      Arca.Repo.locking_transaction(fn -> move(actor, id, "active", "suspended") end)
      |> unwrap()
    end)
    |> Arca.Data.project()
  end

  def suspend(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Resume a suspended row, under the server's live ownership, with
  `deadline` as its deadline, state and deadline in one write: the bearer
  the resume signs is a new one, and the row lives as long as it does. A
  suspended row is resumed whatever its old deadline, since every bearer
  signed before carries its own. An active row before its deadline
  answers as it is; past it, on the database's clock, it is `:expired`. A
  revoked row is `:revoked`, a `deadline` not after the database's clock
  `:expired`, and a validation row, whatever its state, `:validation`,
  each of which writes nothing.
  """
  @spec resume(Prima.Actor.t(), String.t(), DateTime.t()) ::
          {:ok, row()}
          | {:error,
             :not_found
             | :revoked
             | :expired
             | :validation
             | :not_owner
             | :no_athanor
             | :database_error
             | :instance_closed}
  def resume(%Prima.Actor{athanor_id: athanor_id} = actor, id, %DateTime{} = deadline)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.owned(actor.instance, "Arca.FrameCredentials.resume", fn ->
      # The row and the clock are read once the transaction holds the write
      # lock, so a resume that waited behind another write judges the
      # deadline as it acts.
      row = locked_row(actor, id)
      now = Arca.ServerMetaStorage.now!()

      case row do
        nil -> {:error, :not_found}
        %FrameCredential{purpose: "validation"} -> {:error, :validation}
        %FrameCredential{state: "revoked"} -> {:error, :revoked}
        %FrameCredential{state: "suspended"} -> extend(row, "active", deadline, now)
        %FrameCredential{state: "active"} -> standing(row, now)
      end
    end)
  end

  def resume(%Prima.Actor{}, _id, _deadline), do: {:error, :no_athanor}

  @doc """
  Renew an active row, under the server's live ownership: its deadline
  becomes `deadline`, and its state, version and digest
  stay as they are. A suspended row is `:suspended`, a revoked one
  `:revoked`, one past its deadline on the database's clock or a
  `deadline` not after that clock `:expired`, and a validation row,
  whatever its state, `:validation`; none of them is written.
  """
  @spec renew(Prima.Actor.t(), String.t(), DateTime.t()) ::
          {:ok, row()}
          | {:error,
             :not_found
             | :suspended
             | :revoked
             | :expired
             | :validation
             | :not_owner
             | :no_athanor
             | :database_error
             | :instance_closed}
  def renew(%Prima.Actor{athanor_id: athanor_id} = actor, id, %DateTime{} = deadline)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.owned(actor.instance, "Arca.FrameCredentials.renew", fn ->
      row = locked_row(actor, id)
      now = Arca.ServerMetaStorage.now!()

      case row do
        nil -> {:error, :not_found}
        %FrameCredential{purpose: "validation"} -> {:error, :validation}
        %FrameCredential{state: "revoked"} -> {:error, :revoked}
        %FrameCredential{state: "suspended"} -> {:error, :suspended}
        %FrameCredential{state: "active"} -> active_extend(row, deadline, now)
      end
    end)
  end

  def renew(%Prima.Actor{}, _id, _deadline), do: {:error, :no_athanor}

  @doc "Revoke a row, from any state; revoking a revoked row answers it as it is."
  @spec revoke(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :no_athanor | :database_error | :instance_closed}
  def revoke(%Prima.Actor{athanor_id: athanor_id} = actor, id)
      when is_binary(athanor_id) and athanor_id != "" and is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.FrameCredentials.revoke", fn ->
      Arca.Repo.locking_transaction(fn ->
        case locked_row(actor, id) do
          nil -> {:error, :not_found}
          %FrameCredential{state: "revoked"} = row -> {:ok, row}
          row -> set_state(row, row.state, "revoked")
        end
      end)
      |> unwrap()
    end)
    |> Arca.Data.project()
  end

  def revoke(%Prima.Actor{}, _id), do: {:error, :no_athanor}

  @doc """
  Whether the row `id` is a live visit of the share `share_id` by
  `user_id`, read as `Arca.FrameState` reads a frame's credential at a
  put: `active`, of purpose `live`, before its deadline on the database's
  clock, and naming that person and that share. The row is the visitor's,
  in their athanor, read by its id from the share owner's transaction, as
  `Arca.Shares.admits?/2` reads a share: a step of the caller's
  transaction, a visit's admission (`Arca.Execution.admit/3`), so a frame
  that ended before it starts no run.
  """
  @spec visiting?(String.t(), String.t(), String.t()) :: boolean()
  # arca:unscoped-ok a visit's frame credential row is its visitor's athanor's, read by the id the gate read from it, in the admission's transaction in the share owner's athanor; the row must name the visitor and the share.
  # arca:db-raise-ok a step inside the caller's transaction.
  def visiting?(id, share_id, user_id)
      when is_binary(id) and is_binary(share_id) and is_binary(user_id) do
    Arca.Repo.Errors.bound!()

    from(f in FrameCredential,
      where: f.id == ^id and f.user_id == ^user_id and f.share_id == ^share_id
    )
    |> open()
    |> Arca.Repo.exists?()
  end

  @doc false
  @spec open(Ecto.Queryable.t()) :: Ecto.Query.t()
  # The rows of `query` that are an open window: live, active and before
  # their deadline on the database's clock. The one reading of an open
  # frame, which a visit's admission asks of its row (`visiting?/3`) and
  # a leave's read counts (`Arca.SharedThreads.frames!/2`).
  # arca:unscoped-ok the caller's query carries its own scope: a person, a thread, a page or a share.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def open(query) do
    now = Arca.ServerMetaStorage.now!()
    from(f in query, where: f.state == "active" and f.purpose == "live" and f.deadline > ^now)
  end

  @doc """
  Spend the validation row of the frame `frame_id` in the actor's
  athanor, once: revoke it, under the server's live ownership, only when
  it is a `validation` row, `active`, before its deadline on the
  database's clock, the actor's person's, and minted for `expected`: the
  tincture version's publisher, name and version and its digest. Every
  condition is read on the row inside this locking transaction, before it
  writes, so of two consumes of one row exactly one revokes it.

  Answers the revoked row. A row that is absent or fails any condition is
  `:not_live`, and a server that lost its slot `:not_owner`; neither
  writes anything, so a consume for another version, of another
  publisher's tincture of the same name and digest among them, leaves the
  row to the one it was minted for.
  """
  @spec consume(Prima.Actor.t(), String.t(), trialled()) ::
          {:ok, row()}
          | {:error, :not_live | :not_owner | :no_athanor | :database_error | :instance_closed}
  def consume(
        %Prima.Actor{athanor_id: athanor_id} = actor,
        frame_id,
        %{
          reference: %{publisher: publisher, name: name, version: version},
          version_digest: digest
        } = expected
      )
      when is_binary(athanor_id) and athanor_id != "" and is_binary(frame_id) and
             is_binary(publisher) and is_binary(name) and is_binary(version) and
             is_binary(digest) do
    Arca.Repo.owned(actor.instance, "Arca.FrameCredentials.consume", fn ->
      # The row and the clock are read once the transaction holds the write
      # lock, so a consume that waited behind another judges the deadline
      # as it acts.
      row = locked_frame(actor, frame_id)
      now = Arca.ServerMetaStorage.now!()

      if consumable?(row, actor, expected, now),
        do: set_state(row, "active", "revoked"),
        else: {:error, :not_live}
    end)
  end

  def consume(%Prima.Actor{}, _frame_id, _expected), do: {:error, :no_athanor}

  @doc false
  # The retention kind's count: revoked rows of the athanor retired before
  # `cutoff`.
  @spec count_revoked_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def count_revoked_before(%Prima.Instance{} = instance, %DateTime{} = cutoff, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "Arca.FrameCredentials.count_revoked_before", fn ->
      {:ok, cutoff |> retired(athanor_id) |> Arca.Repo.aggregate(:count)}
    end)
  end

  @doc false
  # The retention kind's sweep: delete the athanor's revoked rows retired
  # before `cutoff`. An active or suspended row is never swept, whatever
  # its age: it is a standing, not a record.
  @spec delete_revoked_before(Prima.Instance.t(), DateTime.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  def delete_revoked_before(%Prima.Instance{} = instance, %DateTime{} = cutoff, opts) do
    athanor_id = Keyword.fetch!(opts, :athanor_id)

    Arca.Repo.Errors.on_file(instance, "Arca.FrameCredentials.delete_revoked_before", fn ->
      {count, _} = cutoff |> retired(athanor_id) |> Arca.Repo.delete_all()
      {:ok, count}
    end)
  end

  # ---- internals -------------------------------------------------------------

  # A shared thread's frame stands on the person's seat, the open thread
  # and its page, read under the thread's lock, which every removal,
  # close and placement takes before it revokes the thread's frames. A
  # visit's frame stands on its share admitting the person, read in this
  # transaction, whose write lock is the one a share's revocation, its
  # audience's move and a seat's end each hold while they revoke the
  # share's visits. A frame of an athanor's own thread, or of none, is
  # not asked.
  # arca:db-raise-ok inside `owned/3`'s transaction.
  defp drawn(changeset) do
    case Ecto.Changeset.get_field(changeset, :share_id) do
      share_id when is_binary(share_id) -> visit_drawn(changeset, share_id)
      nil -> thread_drawn(changeset)
    end
  end

  # The share is another athanor's, read by its id for the row's own
  # person (`Arca.Shares.admits?/2`, which carries the read's marker).
  defp visit_drawn(changeset, share_id) do
    if Arca.Shares.admits?(share_id, Ecto.Changeset.get_field(changeset, :user_id)),
      do: :ok,
      else: {:error, :not_found}
  end

  defp thread_drawn(changeset) do
    thread = Ecto.Changeset.get_field(changeset, :thread)

    case is_binary(thread) && Arca.SharedThreads.lock!(thread) do
      %Arca.Schemas.Thread{archived_at: nil, page_digest: digest} = shared ->
        user_id = Ecto.Changeset.get_field(changeset, :user_id)

        if digest == Ecto.Changeset.get_field(changeset, :version_digest) and
             Arca.SharedThreadMembers.seated?(shared.id, user_id),
           do: :ok,
           else: {:error, :not_found}

      %Arca.Schemas.Thread{} ->
        {:error, :not_found}

      _own_or_none ->
        :ok
    end
  end

  defp changeset(attrs) do
    %FrameCredential{id: Prima.UUID7.generate_id("frc")}
    |> Ecto.Changeset.cast(attrs, [:athanor_id | @required] ++ @optional)
    |> Ecto.Changeset.validate_required([:athanor_id, :purpose | @required])
    |> Ecto.Changeset.validate_inclusion(:source_kind, FrameCredential.source_kinds())
    |> Ecto.Changeset.validate_inclusion(:purpose, FrameCredential.purposes())
    |> Ecto.Changeset.validate_length(:frame_id, min: 1, max: 64)
    |> Ecto.Changeset.validate_length(:thread, min: 1, max: 64)
    |> Ecto.Changeset.validate_change(:share_id, fn :share_id, id ->
      if Prima.UUID7.id?(id, "shr"), do: [], else: [share_id: "is not a share's id"]
    end)
    |> Ecto.Changeset.unique_constraint([:athanor_id, :frame_id])
  end

  defp conflict_or_invalid(errors, changeset) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end),
      do: {:error, :conflict},
      else: {:error, Arca.Data.invalid(changeset)}
  end

  defp unwrap({:ok, {:ok, row}}), do: {:ok, row}
  defp unwrap({:ok, {:error, reason}}), do: {:error, reason}
  defp unwrap({:error, reason}), do: {:error, reason}

  defp locked_row(actor, id) do
    FrameCredential
    |> QueryHelpers.where_tenant(actor)
    |> where([f], f.id == ^id)
    |> Arca.Repo.one()
  end

  # The row of a frame id, which names one open in its athanor, read
  # under the actor's athanor.
  defp locked_frame(actor, frame_id) do
    FrameCredential
    |> QueryHelpers.where_tenant(actor)
    |> where([f], f.frame_id == ^frame_id)
    |> Arca.Repo.one()
  end

  # A row a consume may spend: every condition holds on the row as read
  # before anything is written.
  defp consumable?(
         %FrameCredential{
           purpose: "validation",
           state: "active",
           user_id: user_id,
           publisher: publisher,
           name: name,
           version: version,
           version_digest: digest,
           deadline: deadline
         },
         %Prima.Actor{user_id: user_id},
         %{
           reference: %{publisher: publisher, name: name, version: version},
           version_digest: digest
         },
         now
       )
       when is_binary(user_id) and user_id != "",
       do: DateTime.compare(deadline, now) == :gt

  defp consumable?(_row, _actor, _expected, _now), do: false

  defp move(actor, id, from, to) do
    case locked_row(actor, id) do
      nil -> {:error, :not_found}
      %FrameCredential{purpose: "validation"} -> {:error, :validation}
      %FrameCredential{state: ^to} = row -> {:ok, row}
      %FrameCredential{state: ^from} = row -> set_state(row, from, to)
      %FrameCredential{state: "revoked"} -> {:error, :revoked}
    end
  end

  # An active row's deadline moves only while it has not passed: a frame
  # whose credential ran out is opened again, never renewed.
  defp active_extend(row, deadline, now) do
    with {:ok, row} <- standing(row, now), do: extend(row, "active", deadline, now)
  end

  defp standing(%FrameCredential{deadline: current} = row, now) do
    if DateTime.compare(current, now) == :gt, do: {:ok, row}, else: {:error, :expired}
  end

  # arca:unscoped-ok the row was read under the actor's athanor (`locked_row/2`).
  defp extend(%FrameCredential{} = row, state, deadline, now) do
    if DateTime.compare(deadline, now) == :gt do
      row
      |> Ecto.Changeset.change(state: state, deadline: deadline, updated_at: now)
      |> Arca.Repo.update()
    else
      {:error, :expired}
    end
  end

  defp set_state(%FrameCredential{state: to} = row, _from, to), do: {:ok, row}
  defp set_state(%FrameCredential{state: "revoked"}, _from, _to), do: {:error, :revoked}

  # arca:unscoped-ok the row was read under the actor's athanor (`locked_row/2` or `locked_frame/2`).
  defp set_state(%FrameCredential{state: from} = row, from, to) do
    row
    |> Ecto.Changeset.change(state: to, updated_at: Arca.ServerMetaStorage.now!())
    |> Arca.Repo.update()
  end

  defp set_state(%FrameCredential{}, _from, _to), do: {:error, :revoked}

  @doc false
  @spec owners(Ecto.Queryable.t()) :: [{String.t(), String.t()}]
  # The unrevoked rows `query` names, as `{user_id, id}` sorted by id, read
  # in the caller's transaction before `revoke_all/1` revokes them: a
  # transition that ends a frame's right to a shared thread answers each
  # owner, so its caller announces each revocation once it committed.
  # arca:unscoped-ok the caller's query carries its own scope: a person, a thread, a page or a share.
  # arca:db-raise-ok a transaction step: its callers rescue around it, so a raise rolls a transition back.
  def owners(query) do
    Arca.Repo.Errors.bound!()

    from(f in query, where: f.state != "revoked", select: {f.user_id, f.id}, order_by: f.id)
    |> Arca.Repo.all()
  end

  @doc false
  @spec revoke_all(Ecto.Queryable.t()) :: [String.t()]
  # Revoke every unrevoked row `query` names, in the caller's transaction
  # or its own statement, answering the ids it revoked, sorted. The one
  # revocation statement: `Arca.SecurityTransitions` runs it inside a
  # standing transition's transaction.
  # arca:unscoped-ok the caller's query carries its own scope: an athanor, a person, a source, a shared thread or a share.
  # arca:db-raise-ok a transaction step: its callers rescue around it, so a raise rolls a transition back.
  def revoke_all(query) do
    Arca.Repo.Errors.bound!()

    now = Arca.ServerMetaStorage.now!()

    {_count, ids} =
      Arca.Repo.update_all(
        from(f in query, where: f.state != "revoked", select: f.id),
        set: [state: "revoked", updated_at: now]
      )

    Enum.sort(ids || [])
  end

  defp retired(cutoff, athanor_id) do
    from(f in FrameCredential,
      where: f.athanor_id == ^athanor_id and f.state == "revoked" and f.updated_at < ^cutoff
    )
  end
end
