# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Door.Store do
  @moduledoc """
  The server allowlist: what the door reads and what platform admins edit.

  An allow names a person identifier (`identifier`, `per_…`, how the
  CYFR sign-in's people are named) or the wildcard `*` (`wildcard`); a
  deny names a person of this server (`person`, their `usr_…` id) or a
  person identifier (`Arca.Doors.kinds/1`). An `allow` entry with
  `status: "requested"` is one a member asked for by inviting an
  identifier the door does not admit, or a CYFR sign-in the door refused;
  it admits nobody until a platform admin resolves it. A `deny` entry
  cannot be written for a platform administrator, named by their person
  id or their identifier, nor their identifier's allow removed: an
  administrator is never shut out. A deny, a removal and the rejection of
  a request each read their entry and the mark and write in one
  transaction under the administrators' lock, the one a marking takes
  (`Arca.Users.with_admins_locked/2`), so a person made an administrator
  meanwhile is either seen or waits for the write, and nothing read before
  that transaction decides it.

  The rows are `Arca.Doors`', asked as the server (`Prima.Actor.system/0`).
  The door is consulted **before** a session exists, so at admission time
  there is no caller actor to pass: the question "does this server admit
  this identity?" is the server's own, whoever prompted it. An entry is a
  plain map here, never a schema struct.

  Reads that decide admission — `find/2` and everything built on it —
  refuse when the store cannot answer, because "no such entry" and "we
  could not look" are different answers and the door is where that
  difference decides who gets in. The two display reads default to empty
  instead, each saying so at its own call site.
  """

  alias Arca.Doors

  @allow_kinds Doors.kinds("allow")
  @deny_kinds Doors.kinds("deny")

  @typedoc "A door row as this module hands it on: the eleven columns, as a plain map."
  @type entry :: Doors.entry()

  @doc """
  Every entry, allowed and requested, newest first; `{:error, :unavailable}`
  when the store did not answer, never none.
  """
  @spec list(Prima.Instance.t()) :: {:ok, [entry()]} | {:error, :unavailable}
  def list(instance), do: read(Doors.list(actor(instance)))

  @doc """
  The pending requests, oldest first; `{:error, :unavailable}` when the
  store did not answer, never none.
  """
  @spec requests(Prima.Instance.t()) :: {:ok, [entry()]} | {:error, :unavailable}
  def requests(instance), do: read(Doors.requests(actor(instance)))

  defp read({:ok, entries}), do: {:ok, entries}
  defp read({:error, _unanswered}), do: {:error, :unavailable}

  @spec get(Prima.Instance.t(), String.t()) ::
          {:ok, entry()} | {:error, :not_found | :database_error}
  def get(instance, id) when is_binary(id), do: Doors.get(actor(instance), id)

  @typedoc """
  What an allow or a deny writes beside its kind and value: `note:`, why,
  and `label:`, the handle an identifier entry was made from.
  """
  @type write_opts :: [note: String.t() | nil, label: String.t() | nil]

  @doc """
  Write an allow entry (or turn an existing deny / request into one).
  `kind` is `"identifier"` or `"wildcard"`.

  A write states the entry's note and label anew, so a label always names
  the handle the entry's latest write was made from: a later allow or
  deny of the same identifier by another handle relabels it, and one by
  the identifier itself clears the label.
  """
  @spec allow(Prima.Instance.t(), String.t(), String.t(), String.t() | nil, write_opts()) ::
          {:ok, entry()} | {:error, term()}
  def allow(%Prima.Instance{} = instance, kind, value, added_by, opts \\ [])
      when kind in @allow_kinds do
    opts = Keyword.validate!(opts, [:note, :label])

    upsert(instance, kind, value, %{
      effect: "allow",
      status: "allowed",
      added_by: added_by,
      note: opts[:note],
      label: opts[:label]
    })
  end

  @doc """
  Write an identifier allow, or turn a request or an allow of it into
  one, unless its row is a deny: one conditional write
  (`Arca.Doors.allow_unless_denied/3`), ordered against a deny's write of
  the same identifier, so it never turns a deny into an allow, whichever
  committed first. An invitation's redemption writes it in its own
  transaction (`Sanctum.Invitations`) and rolls back on `{:error,
  :denied}`. `opts` and the label as `allow/5` writes them.
  """
  @spec allow_unless_denied(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          String.t() | nil,
          write_opts()
        ) ::
          {:ok, entry()} | {:error, :denied | term()}
  def allow_unless_denied(
        %Prima.Instance{} = instance,
        "identifier" = kind,
        value,
        added_by,
        opts \\ []
      )
      when is_binary(value) do
    opts = Keyword.validate!(opts, [:note, :label])

    Doors.allow_unless_denied(actor(instance), {kind, value}, %{
      added_by: added_by,
      note: opts[:note],
      label: opts[:label]
    })
  end

  @doc """
  Write a deny entry (or turn an existing allow / request into one).
  `kind` is `"person"` or `"identifier"`; `opts` and the label as
  `allow/5` writes them. Refuses a platform administrator
  (`:platform_admin`), named by their person id or their identifier, and
  writes nothing when the store cannot answer (`:unavailable`).
  """
  @spec deny(Prima.Instance.t(), String.t(), String.t(), String.t() | nil, write_opts()) ::
          {:ok, entry()} | {:error, :platform_admin | :unavailable | term()}
  def deny(%Prima.Instance{} = instance, kind, value, added_by, opts \\ [])
      when kind in @deny_kinds do
    opts = Keyword.validate!(opts, [:note, :label])

    # A deny answers whatever request produced the row: the member who
    # asked is no longer who this entry is about.
    admins_locked(instance, fn marked? ->
      if marked?.({kind, value}) do
        {:error, :platform_admin}
      else
        upsert(instance, kind, value, %{
          effect: "deny",
          status: "allowed",
          added_by: added_by,
          note: opts[:note],
          label: opts[:label],
          requested_by: nil
        })
      end
    end)
  end

  @doc """
  Delete the entry `id` while it is still of `effect` (`"allow"` or
  `"deny"`), the one its remover was shown, answering the entry as it
  stood when it was removed. An entry of the same id that turned into the
  other effect since (a deny written over an allow of the same value) is
  not removed and answers `:changed`. Refuses the allow of a platform administrator's identifier
  (`:platform_admin`), as `deny/5` refuses a deny of them: the door has no
  exception for the administrator, so removing it would shut them out of
  their own CYFR. The entry and the mark are read inside the transaction
  that removes it. When the store cannot answer it removes nothing
  (`:unavailable`).
  """
  @spec remove(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, entry()}
          | {:error, :not_found | :changed | :platform_admin | :unavailable | :not_owner}
  def remove(instance, id, effect) when is_binary(id) and effect in ["allow", "deny"],
    do: deleted(instance, id, {:effect, effect})

  # Reads the entry `id` and whether the person it names carries the mark,
  # decides, and deletes it, all in one transaction, whose write lock keeps
  # a concurrent allow or approval out:
  # `:request` deletes only a pending request (`:not_a_request`), and
  # `{:effect, effect}` only an entry still of that effect (`:changed`).
  defp deleted(instance, id, which) do
    admins_locked(instance, fn marked? ->
      with {:ok, entry} <- Doors.lock(actor(instance), id),
           :ok <- deletable(entry, which, marked?),
           :ok <- Doors.delete(actor(instance), id),
           do: {:ok, entry}
    end)
  end

  # An administrator's allow is refused first, whatever the remover was
  # shown: that refusal stands however the entry changes.
  defp deletable(entry, which, marked?) do
    with :ok <- unmarked(entry, marked?), do: as_shown(entry, which)
  end

  defp unmarked(%{effect: "allow", kind: "identifier", value: value}, marked?),
    do: if(marked?.({"identifier", value}), do: {:error, :platform_admin}, else: :ok)

  defp unmarked(_entry, _marked?), do: :ok

  defp as_shown(%{status: status}, :request) when status != "requested",
    do: {:error, :not_a_request}

  defp as_shown(%{effect: effect}, {:effect, shown}) when effect != shown, do: {:error, :changed}
  defp as_shown(_entry, _which), do: :ok

  # `write` in one transaction under the administrators' lock, given
  # whether a person carries the mark. A store that cannot answer refuses
  # (`:unavailable`), never lets it through.
  defp admins_locked(instance, write) do
    case Arca.Users.with_admins_locked(actor(instance), write) do
      {:error, :database_error} -> {:error, :unavailable}
      answer -> answer
    end
  end

  @doc """
  Record that someone wants the person identifier `value` let in — one a
  member invited, or one whose CYFR sign-in the door refused.

  Idempotent, and it says which it was: a real entry for that value (allow or
  deny) is left untouched and answers `:existing`, so the caller does not tell
  the operator someone is waiting at a door that already has its answer. That
  also bounds it — one row per identifier, ever, however many times it is
  asked. A request still pending that carries no label takes the one a later
  ask knows, so a name the first refusal could not learn reaches the
  operator once it is known.

  A request is not an allow: `allowed/3` needs `status: "allowed"`, which
  only `resolve/4` writes. `opts` as `allow/5` takes them: `label:` is the
  name the identifier holds, so the operator sees who is asking.
  """
  @spec request(Prima.Instance.t(), String.t(), String.t(), String.t() | nil, write_opts()) ::
          {:ok, :created | :existing, entry()} | {:error, term()}
  def request(%Prima.Instance{} = instance, "identifier" = kind, value, requested_by, opts \\ [])
      when is_binary(value) do
    opts = Keyword.validate!(opts, [:note, :label])

    label = opts[:label]

    case find(instance, kind, value) do
      {:ok, %{status: "requested", label: nil} = entry} when is_binary(label) ->
        with {:ok, labelled} <- Doors.label_request(actor(instance), entry.id, label),
             do: {:ok, :existing, labelled}

      {:ok, entry} ->
        {:ok, :existing, entry}

      {:error, :not_found} ->
        insert_new(instance, %{
          kind: kind,
          value: value,
          effect: "allow",
          status: "requested",
          requested_by: requested_by,
          note: opts[:note],
          label: label
        })

      {:error, _} = err ->
        err
    end
  end

  @doc """
  The handle the entry of the person identifier `identifier` carries
  (`label:`), or nil: no entry, none on it, or no answer.
  """
  @spec label(Prima.Instance.t(), String.t()) :: String.t() | nil
  def label(instance, identifier) when is_binary(identifier) do
    case find(instance, "identifier", identifier) do
      {:ok, %{label: label}} -> label
      {:error, _none} -> nil
    end
  end

  @doc """
  Take back the request `asker`'s invitation of `identifier` raised, once
  no thread holds an invitation for it: the request and the invitations
  are read and the request deleted in one transaction, so an invitation
  made meanwhile keeps it or raises it again. Answers whether one went;
  an answered request, or one someone else raised, stays.
  """
  @spec take_back(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, boolean()} | {:error, term()}
  def take_back(instance, identifier, asker) when is_binary(identifier) and is_binary(asker) do
    admins_locked(instance, fn _marked? ->
      with {:ok, %{status: "requested", requested_by: ^asker, id: id}} <-
             find(instance, "identifier", identifier),
           {:ok, false} <- Arca.SharedThreadMembers.invited?(actor(instance), identifier),
           :ok <- Doors.delete(actor(instance), id) do
        {:ok, true}
      else
        {:ok, _stays} -> {:ok, false}
        {:error, :not_found} -> {:ok, false}
        {:error, _} = error -> error
      end
    end)
  end

  @doc """
  Approve (`:allow`) or drop (`:reject`) a request. A rejection is a
  removal (`remove/3`), whose transaction reads the entry and finds it
  still a request.
  """
  @spec resolve(Prima.Instance.t(), String.t(), :allow | :reject, String.t() | nil) ::
          {:ok, entry()} | :ok | {:error, term()}
  def resolve(instance, id, :allow, admin_user_id) do
    case get(instance, id) do
      {:ok, %{status: "requested"} = entry} ->
        update(instance, entry, %{status: "allowed", added_by: admin_user_id})

      {:ok, _entry} ->
        {:error, :not_a_request}

      {:error, _} = err ->
        err
    end
  end

  def resolve(instance, id, :reject, _admin_user_id) do
    with {:ok, _entry} <- deleted(instance, id, :request), do: :ok
  end

  # ---- what the door reads ---------------------------------------------------

  @typedoc """
  What a door read says. `{:ok, true | false}` is an answer the store gave;
  `{:error, :unavailable}` is no answer at all, and is never folded into
  either — `Sanctum.Door` refuses on it rather than admitting or denying
  without having looked.
  """
  @type answer :: {:ok, boolean()} | {:error, :unavailable}

  @doc """
  Is there a deny entry for this person (their `usr_…` id) or person
  identifier? Deliberately reads `effect` alone — unlike `allowed/3`,
  which also wants `status: "allowed"` — so a deny row is honoured
  whatever its status says: a malformed or half-written deny must never
  read as an admit.
  """
  @spec denied(Prima.Instance.t(), String.t() | nil, String.t() | nil) :: answer()
  def denied(instance, user_id, identifier) do
    [{"person", user_id}, {"identifier", identifier}]
    |> Enum.reject(&match?({_kind, nil}, &1))
    |> Enum.reduce_while({:ok, false}, fn {kind, value}, acc ->
      case find(instance, kind, value) do
        {:ok, %{effect: "deny"}} -> {:halt, {:ok, true}}
        {:ok, _entry} -> {:cont, acc}
        {:error, :not_found} -> {:cont, acc}
        {:error, _} -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  @doc "Is `*` on the list?"
  @spec wildcard(Prima.Instance.t()) :: answer()
  def wildcard(instance), do: in_force(find(instance, "wildcard", "*"))

  @doc "Is this exact person identifier allowed (a request does not count)?"
  @spec allowed(Prima.Instance.t(), String.t(), String.t() | nil) :: answer()
  def allowed(_instance, _kind, nil), do: {:ok, false}
  def allowed(instance, "identifier" = kind, value), do: in_force(find(instance, kind, value))

  defp in_force({:ok, %{effect: "allow", status: "allowed"}}), do: {:ok, true}
  defp in_force({:ok, _entry}), do: {:ok, false}
  defp in_force({:error, :not_found}), do: {:ok, false}
  defp in_force({:error, _reason}), do: {:error, :unavailable}

  # ---- internal --------------------------------------------------------------

  # The door is asked before anyone has signed in, so there is no caller
  # actor to carry: the server asks its own question, with the platform
  # scope `Arca.Doors` gates the table on.
  defp actor(instance), do: Prima.Actor.system(instance)

  defp find(instance, kind, value), do: Doors.find(actor(instance), kind, value)

  defp upsert(instance, kind, value, attrs) do
    case find(instance, kind, value) do
      {:ok, entry} ->
        update(instance, entry, attrs)

      {:error, :not_found} ->
        case insert_new(instance, Map.merge(attrs, %{kind: kind, value: value})) do
          {:ok, :created, entry} -> {:ok, entry}
          {:ok, :existing, entry} -> update(instance, entry, attrs)
          {:error, _} = err -> err
        end

      {:error, _} = err ->
        err
    end
  end

  # The unique `[kind, value]` index is the arbiter: an insert that lost the
  # race to another write of the same entry answers the row that landed.
  defp insert_new(instance, attrs) do
    case Doors.insert(actor(instance), attrs) do
      {:ok, entry} ->
        {:ok, :created, entry}

      {:error, :already_exists} ->
        with {:ok, entry} <- find(instance, attrs.kind, attrs.value), do: {:ok, :existing, entry}

      {:error, _} = error ->
        error
    end
  end

  defp update(instance, %{id: id}, attrs), do: Doors.update(actor(instance), id, attrs)
end
