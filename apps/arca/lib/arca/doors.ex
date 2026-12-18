# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Doors do
  @moduledoc """
  The server allowlist rows (`Arca.Schemas.ServerAllowlistEntry`) — the
  door: who may sign in to this server at all.

  Rows, and the one reading of who the rows admit. Which of them an
  operator may write and what a refusal says are `Sanctum.Door`'s; this
  module reads and writes the table and says which of the three things
  happened — the row is there, the row is not there, or the store could
  not answer. Who the door admits is one query, `admitted_people/0`: a
  person whose standing no denial changed (`"active"`; a denial writes
  `"denied"` in the transaction that ejects them, before or after its
  entry is written), whose identity names an identifier, whom no deny
  names (their
  `usr_…` id or that identifier, a deny of any status), and whom `*` or
  an allow of that identifier admits (an allow in force). The door's
  verdict (`admits/2`), the people a person sees on this CYFR
  (`Arca.Users.admitted/2`) and a pair's check inside its own transaction
  (`Arca.Users.admitted!/1`) each read it, so no second reading of who is
  here exists.

  ## The first argument

  Every facade here takes `%Prima.Actor{}` first, and matches `scope:
  :platform` in the head rather than an athanor id.

  A door entry carries no athanor and cannot: the door is asked **before**
  a session exists, so at admission time there is no tenant, no person and
  no credential to scope a read to. What a door row belongs to is the
  server, and the authority that reaches it is the platform scope.
  `Prima.Actor.system/1` carries it — that is how `Sanctum.Door` asks at
  sign-in, the server asking its own question on behalf of someone who is
  not yet anyone here. A platform admin's context projects the same scope
  (`Sanctum.Context.actor/1`), so the operator verbs that edit the door
  need no authority beyond the one their operation was already gated on,
  and an operator's write never has to borrow the server's own.

  An athanor-scoped actor — any ordinary caller — is refused with
  `{:error, :not_platform}` before any query, so a tenant's code cannot
  enumerate or edit who may sign in to the server it runs on. Anything
  that is not an actor at all — a `%Sanctum.Context{}`, a bare id — matches
  no head and raises.

  Nothing here reads an athanor, so no head guards one. The empty-string
  athanor that is an unresolved identity elsewhere has no meaning at this
  table, and an empty **entry id** is not one either: entry ids arrive from
  an operator over the wire, no row carries one, and `{:error, :not_found}`
  is the true answer rather than a sentinel standing in for a refusal.

  ## What crosses

  Plain maps with the row's eleven fields, and typed errors. No schema
  struct and no changeset leaves this module: `{:error, :already_exists}`
  is a lost race for the unique `[kind, value]` pair, and
  `{:error, {:invalid, errors}}` carries a map of field to rendered
  messages rather than the changeset that produced them.
  """

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{PersonIdentity, ServerAllowlistEntry, User}

  @columns [
    :id,
    :kind,
    :value,
    :effect,
    :status,
    :requested_by,
    :added_by,
    :note,
    :label,
    :created_at,
    :updated_at
  ]

  @typedoc "One door row as it crosses the boundary."
  @type entry :: %{
          id: String.t(),
          kind: String.t(),
          value: String.t(),
          effect: String.t(),
          status: String.t(),
          requested_by: String.t() | nil,
          added_by: String.t() | nil,
          note: String.t() | nil,
          label: String.t() | nil,
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @type refusal :: {:error, :not_platform | :database_error | :instance_closed}

  @doc "The kinds a door row may name, as the rows themselves define them."
  @spec kinds() :: [String.t()]
  def kinds, do: ServerAllowlistEntry.kinds()

  @doc "The kinds an entry of `effect` (`\"allow\"` or `\"deny\"`) may name."
  @spec kinds(String.t()) :: [String.t()]
  def kinds(effect), do: ServerAllowlistEntry.kinds(effect)

  @doc "Every entry, allowed and requested, newest first."
  @spec list(Prima.Actor.t()) :: {:ok, [entry()]} | refusal()
  def list(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.list", fn ->
      {:ok,
       Arca.Repo.all(from(e in ServerAllowlistEntry, order_by: [desc: e.created_at]))
       |> Enum.map(&row/1)}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}), do: {:error, :not_platform}

  @doc """
  The identifier allows in force whose account no person here holds yet,
  newest first: an allow written ahead of time for someone who has not
  come (`Sanctum.Door`), which the People page shows under Invited.
  """
  @spec waiting(Prima.Actor.t()) :: {:ok, [entry()]} | refusal()
  def waiting(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.waiting", fn ->
      held = from(i in PersonIdentity, select: i.identifier)

      query =
        from(e in ServerAllowlistEntry,
          where:
            e.kind == "identifier" and e.effect == "allow" and e.status == "allowed" and
              e.value not in subquery(held),
          order_by: [desc: e.created_at]
        )

      {:ok, Arca.Repo.all(query) |> Enum.map(&row/1)}
    end)
    |> Arca.Data.project()
  end

  def waiting(%Prima.Actor{}), do: {:error, :not_platform}

  @doc "One entry by id."
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, entry()} | {:error, :not_found} | refusal()
  def get(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.get", fn ->
      case Arca.Repo.get(ServerAllowlistEntry, id) do
        nil -> {:error, :not_found}
        entry -> {:ok, row(entry)}
      end
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, id) when is_binary(id), do: {:error, :not_platform}

  @doc """
  One entry by id, read inside the enclosing locking transaction, whose
  write lock holds until it ends, so a change decided on what it reads is
  not written over by another writer's change before it commits. Raises
  outside a transaction.
  """
  @spec lock(Prima.Actor.t(), String.t()) :: {:ok, entry()} | {:error, :not_found} | refusal()
  # arca:db-raise-ok raises outside a transaction, as its doc says; its caller holds one
  def lock(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.bound!(actor)

    unless Arca.Repo.in_transaction?(),
      do: raise("Arca.Doors.lock/2 called outside a transaction")

    Arca.Repo.Errors.with_db_rescue("Arca.Doors.lock", fn ->
      case from(e in ServerAllowlistEntry, where: e.id == ^id)
           |> Arca.Repo.one() do
        nil -> {:error, :not_found}
        entry -> {:ok, row(entry)}
      end
    end)
    |> Arca.Data.project()
  end

  def lock(%Prima.Actor{}, id) when is_binary(id), do: {:error, :not_platform}

  @doc """
  The one entry for `kind` and `value`, the pair the unique index is on.

  `{:error, :not_found}` is "no such row" and `{:error, :database_error}`
  is "we could not look" — the door is where that difference decides who
  gets in, so the two are never collapsed here.
  """
  @spec find(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, entry()} | {:error, :not_found} | refusal()
  def find(%Prima.Actor{scope: :platform} = actor, kind, value)
      when is_binary(kind) and is_binary(value) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.find", fn ->
      case Arca.Repo.get_by(ServerAllowlistEntry, kind: kind, value: value) do
        nil -> {:error, :not_found}
        entry -> {:ok, row(entry)}
      end
    end)
    |> Arca.Data.project()
  end

  def find(%Prima.Actor{}, kind, value) when is_binary(kind) and is_binary(value),
    do: {:error, :not_platform}

  @doc """
  The people the door admits now (`admitted_people/0`), oldest first, each
  with their name here, whether they carry the platform administrator's
  mark, when they came, and the id of the allow of their own account
  (`allow`, nil for one `*` alone admits): the People page's list.
  """
  @spec here(Prima.Actor.t()) ::
          {:ok,
           [
             %{
               user_id: String.t(),
               name: String.t() | nil,
               admin: boolean(),
               since: DateTime.t(),
               allow: String.t() | nil
             }
           ]}
          | refusal()
  def here(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.here", fn ->
      query =
        from([person: u, identity: i] in admitted_people(),
          left_join: a in ServerAllowlistEntry,
          on:
            a.kind == "identifier" and a.value == i.identifier and a.effect == "allow" and
              a.status == "allowed",
          order_by: [asc: u.created_at, asc: u.id],
          select: %{
            user_id: u.id,
            name: u.namespace,
            admin: not is_nil(u.platform_admin_at),
            since: u.created_at,
            allow: a.id
          }
        )

      {:ok, Arca.Repo.all(query)}
    end)
    |> Arca.Data.project()
  end

  def here(%Prima.Actor{}), do: {:error, :not_platform}

  @doc """
  Whether the door admits the person `user_id` now (`admitted_people/0`):
  `{:ok, false}` for a person it refuses and for an id no person holds,
  and `{:error, :database_error}` when the store could not answer, which
  the door never reads as either.
  """
  @spec admits(Prima.Actor.t(), String.t()) :: {:ok, boolean()} | refusal()
  def admits(%Prima.Actor{scope: :platform} = actor, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.admits", fn ->
      {:ok, Arca.Repo.exists?(from([person: u] in admitted_people(), where: u.id == ^user_id))}
    end)
  end

  def admits(%Prima.Actor{}, user_id) when is_binary(user_id), do: {:error, :not_platform}

  @doc false
  # The people the door admits, as a query over `users` (binding
  # `:person`, their identity `:identity`), the module doc's one rule:
  # read by `admits/2`, by `Arca.Users.admitted/2` and, inside a pair's
  # transaction, by `Arca.Users.admitted!/1`. A person with no identity
  # names no account and stands on nothing.
  @spec admitted_people() :: Ecto.Query.t()
  def admitted_people do
    from(q in standing_people(),
      where:
        exists(
          from(a in ServerAllowlistEntry,
            where:
              a.effect == "allow" and a.status == "allowed" and
                ((a.kind == "wildcard" and a.value == "*") or
                   (a.kind == "identifier" and a.value == parent_as(:identity).identifier))
          )
        )
    )
  end

  # The people whose standing no denial changed, whose identity names an
  # identifier and whom no deny names: the rule's first half, beside
  # which an allow in force admits them (`admitted_people/0`).
  defp standing_people do
    from(u in User,
      as: :person,
      join: i in PersonIdentity,
      as: :identity,
      on: i.user_id == u.id,
      where:
        u.status == "active" and
          not exists(
            from(d in ServerAllowlistEntry,
              where:
                d.effect == "deny" and
                  ((d.kind == "person" and d.value == parent_as(:person).id) or
                     (d.kind == "identifier" and d.value == parent_as(:identity).identifier))
            )
          )
    )
  end

  @doc """
  Write a new entry, minting its id and both timestamps.

  `{:error, :already_exists}` when the `[kind, value]` pair is taken —
  the unique index is the arbiter of a race between two writers of the
  same entry, and the caller decides what to do with the row that landed.
  """
  @spec insert(Prima.Actor.t(), map()) ::
          {:ok, entry()} | {:error, :already_exists | {:invalid, map()}} | refusal()
  def insert(%Prima.Actor{scope: :platform} = actor, attrs) when is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.insert", fn ->
      now = DateTime.utc_now()

      %ServerAllowlistEntry{}
      |> ServerAllowlistEntry.changeset(
        attrs
        |> Map.take(@columns)
        |> Map.merge(%{id: Prima.UUID7.generate_id("door"), created_at: now, updated_at: now})
      )
      |> Arca.Repo.insert()
      |> written()
    end)
    |> Arca.Data.project()
  end

  def insert(%Prima.Actor{}, attrs) when is_map(attrs), do: {:error, :not_platform}

  @doc """
  Write the allow `attrs` describes for `{kind, value}`, unless that row
  is a deny: one conditional write, an insert that on the `[kind, value]`
  conflict updates the row only where its effect is not `deny`. It runs
  in the caller's transaction, after the writes it follows.

  The transaction's write lock orders it against every other write, so a
  deny that committed first is the row this write finds and leaves, and
  a deny that comes later waits for this transaction. `{:error, :denied}`
  when the row is a deny, the caller's to roll its transaction back on.
  """
  @spec allow_unless_denied(Prima.Actor.t(), {String.t(), String.t()}, map()) ::
          {:ok, entry()} | {:error, :denied | {:invalid, map()} | :not_platform}
  # arca:db-raise-ok a step inside the redemption's transaction, whose caller
  # rescues around it.
  def allow_unless_denied(%Prima.Actor{scope: :platform} = actor, {kind, value}, attrs)
      when is_binary(kind) and is_binary(value) and is_map(attrs) do
    Arca.Repo.Errors.bound!(actor)

    now = DateTime.utc_now()

    changeset =
      ServerAllowlistEntry.changeset(
        %ServerAllowlistEntry{},
        attrs
        |> Map.take([:added_by, :note, :label])
        |> Map.merge(%{
          id: Prima.UUID7.generate_id("door"),
          kind: kind,
          value: value,
          effect: "allow",
          status: "allowed",
          created_at: now,
          updated_at: now
        })
      )

    with {:ok, %ServerAllowlistEntry{} = entry} <- Ecto.Changeset.apply_action(changeset, :insert) do
      allowed =
        from(e in ServerAllowlistEntry,
          where: e.effect != "deny",
          update: [
            set: [
              status: "allowed",
              added_by: ^entry.added_by,
              note: ^entry.note,
              label: ^entry.label,
              updated_at: ^now
            ]
          ]
        )

      case Arca.Repo.insert_all(ServerAllowlistEntry, [Map.take(entry, @columns)],
             on_conflict: allowed,
             conflict_target: [:kind, :value],
             returning: @columns
           ) do
        {1, [row]} -> {:ok, row(row)}
        {0, _none} -> {:error, :denied}
      end
    else
      {:error, %Ecto.Changeset{} = invalid} -> written({:error, invalid})
    end
  end

  def allow_unless_denied(%Prima.Actor{}, {_kind, _value}, attrs) when is_map(attrs),
    do: {:error, :not_platform}

  @doc """
  Change the entry `id` names, stamping `updated_at`.

  `{:error, :not_found}` when the row is gone — a caller that read it
  first and writes into the gap learns that it lost, rather than being
  answered with the row it remembered.
  """
  @spec update(Prima.Actor.t(), String.t(), map()) ::
          {:ok, entry()} | {:error, :not_found | :already_exists | {:invalid, map()}} | refusal()
  def update(%Prima.Actor{scope: :platform} = actor, id, attrs)
      when is_binary(id) and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.update", fn ->
      case Arca.Repo.get(ServerAllowlistEntry, id) do
        nil ->
          {:error, :not_found}

        entry ->
          entry
          |> ServerAllowlistEntry.changeset(
            attrs
            |> Map.take(@columns)
            |> Map.put(:updated_at, DateTime.utc_now())
          )
          |> Arca.Repo.update()
          |> written()
      end
    end)
    |> Arca.Data.project()
  end

  def update(%Prima.Actor{}, id, attrs) when is_binary(id) and is_map(attrs),
    do: {:error, :not_platform}

  @doc """
  Turn the switch off (`Sanctum.Door`): in one transaction, `*` removed,
  then an allow of their own for every person `*` alone admits
  (`admitted_people/0`) who came in while it was on, added by `added_by`
  and labelled with the name each holds here. Nobody who is in is put out
  by it.

  Every admission writes the allow of the account it admits, a return
  while `*` is on among them (`own_allow/2`), so a person `*` alone admits
  is one who came in before that rule, or one removed. The two are told
  apart by when the person was made against when `*` was written: a
  removal happens only while the switch is off, so someone removed was
  here before the switch went on, and someone who came in by it was made
  after. Answers how many allows it wrote, or `{:error, :not_found}` when
  the switch is off already.
  """
  @spec switch_off(Prima.Actor.t(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, :not_found | :not_owner} | refusal()
  def switch_off(%Prima.Actor{scope: :platform} = actor, added_by) do
    Arca.Repo.owned(actor.instance, "Arca.Doors.switch_off", fn ->
      case Arca.Repo.delete_all(
             from(e in ServerAllowlistEntry,
               where: e.kind == "wildcard" and e.value == "*" and e.effect == "allow",
               select: e.created_at
             )
           ) do
        {0, _none} ->
          {:error, :not_found}

        {_removed, [on_since | _]} ->
          people = from([person: u] in on_switch_alone(), where: u.created_at >= ^on_since)

          {:ok, own_allows(actor, people, added_by, "here when the switch went off")}
      end
    end)
  end

  def switch_off(%Prima.Actor{}, _added_by), do: {:error, :not_platform}

  @doc """
  Write the person `user_id` an allow of their own where they stand and
  none admits them, as `*` lets them in (`Sanctum.SignIn`): every
  admission writes the allow of the account it admits, so the switch going
  off keeps them. In one transaction, so a block that committed first
  leaves nothing to write. Answers whether it wrote one.
  """
  @spec own_allow(Prima.Actor.t(), String.t()) :: {:ok, boolean()} | refusal()
  def own_allow(%Prima.Actor{scope: :platform} = actor, user_id) when is_binary(user_id) do
    Arca.Repo.owned(actor.instance, "Arca.Doors.own_allow", fn ->
      people = from([person: u] in on_switch_alone(), where: u.id == ^user_id)
      {:ok, own_allows(actor, people, user_id, "came back while anyone could join") == 1}
    end)
  end

  def own_allow(%Prima.Actor{}, user_id) when is_binary(user_id), do: {:error, :not_platform}

  # The people `*` alone admits: whom no denial or deny keeps out and no
  # allow of their own admits.
  defp on_switch_alone do
    from([identity: i] in standing_people(),
      where:
        not exists(
          from(a in ServerAllowlistEntry,
            where:
              a.kind == "identifier" and a.effect == "allow" and a.status == "allowed" and
                a.value == parent_as(:identity).identifier
          )
        )
    )
  end

  # Inside the caller's transaction: an allow of their own for each of
  # `people`.
  defp own_allows(actor, people, added_by, note) do
    people =
      from([person: u, identity: i] in people, select: {i.identifier, u.namespace})
      |> Arca.Repo.all()

    for {identifier, name} <- people do
      {:ok, _entry} =
        allow_unless_denied(actor, {"identifier", identifier}, %{
          added_by: added_by,
          note: note,
          label: if(name in [nil, ""], do: nil, else: name)
        })
    end

    length(people)
  end

  @doc "Delete the entry `id` names."
  @spec delete(Prima.Actor.t(), String.t()) :: :ok | {:error, :not_found} | refusal()
  def delete(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Doors.delete", fn ->
      case Arca.Repo.delete_all(from(e in ServerAllowlistEntry, where: e.id == ^id)) do
        {0, _} -> {:error, :not_found}
        _ -> :ok
      end
    end)
    |> Arca.Data.project()
  end

  def delete(%Prima.Actor{}, id) when is_binary(id), do: {:error, :not_platform}

  # ---- internal --------------------------------------------------------------

  defp written({:ok, entry}), do: {:ok, row(entry)}

  defp written({:error, %Ecto.Changeset{} = changeset}) do
    errors = Ecto.Changeset.traverse_errors(changeset, fn {message, _opts} -> message end)

    if taken?(changeset), do: {:error, :already_exists}, else: {:error, {:invalid, errors}}
  end

  # The unique `[kind, value]` index reports on the first field of the pair.
  defp taken?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {field, {_message, meta}} ->
      field == :kind and meta[:constraint] == :unique
    end)
  end

  defp row(%ServerAllowlistEntry{} = entry), do: Map.take(entry, @columns)
end
