# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Door.Store do
  @moduledoc """
  The server allowlist: what the door reads and what platform admins edit.

  An allow names a person identifier (`identifier`, `per_…`, how the
  CYFR sign-in's people are named) or the wildcard `*` (`wildcard`); a
  deny names a person of this server (`person`, their `usr_…` id) or a
  person identifier (`Arca.Doors.kinds/1`). `*` is the switch: anyone with
  this CYFR's link may join while it is written (`switch_off/1` takes it
  away, never `remove/4`). A block is one row, whichever way its person
  was named: the deny of their account's identifier, which takes the
  place of their allow (`deny/5`), so its removal lets nobody in. A deny
  of the person is written only for an id that names no account here, and
  an older door wrote one beside the allow, which goes with it
  (`remove/4`). Entries of `status: "requested"`, which an
  older door wrote for a refused sign-in or a chat's invitation, admit
  nobody and are read by nothing here. A `deny` entry
  cannot be written for a platform administrator, named by their person
  id or their identifier, nor their identifier's allow removed: an
  administrator is never shut out. A deny and a removal each read their
  entry and the mark and write in one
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
  difference decides who gets in.
  """

  alias Arca.Doors

  @allow_kinds Doors.kinds("allow")
  @deny_kinds Doors.kinds("deny")

  @typedoc "A door row as this module hands it on: the eleven columns, as a plain map."
  @type entry :: Doors.entry()

  @doc """
  Every entry, newest first; `{:error, :unavailable}` when the store did
  not answer, never none.
  """
  @spec list(Prima.Instance.t()) :: {:ok, [entry()]} | {:error, :unavailable}
  def list(instance), do: read(Doors.list(actor(instance)))

  @doc """
  The people the door admits now, oldest first (`Arca.Doors.here/1`);
  `{:error, :unavailable}` when the store did not answer, never none.
  """
  @spec here(Prima.Instance.t()) :: {:ok, [map()]} | {:error, :unavailable}
  def here(instance), do: read(Doors.here(actor(instance)))

  @doc """
  The identifier allows whose account no person here holds yet, newest
  first (`Arca.Doors.waiting/1`); `{:error, :unavailable}` when the store
  did not answer, never none.
  """
  @spec waiting(Prima.Instance.t()) :: {:ok, [entry()]} | {:error, :unavailable}
  def waiting(instance), do: read(Doors.waiting(actor(instance)))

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
  the identifier itself clears the label. The `*` entry is the switch
  that opens this CYFR to joining through its link (`Sanctum.Link`).
  """
  @spec allow(Prima.Instance.t(), String.t(), String.t(), String.t() | nil, write_opts()) ::
          {:ok, entry()} | {:error, term()}
  def allow(%Prima.Instance{} = instance, kind, value, added_by, opts \\ [])
      when kind in @allow_kinds do
    opts = Keyword.validate!(opts, [:note, :label])

    instance
    |> upsert(kind, value, %{
      effect: "allow",
      status: "allowed",
      added_by: added_by,
      note: opts[:note],
      label: opts[:label]
    })
    |> switched_on(instance)
  end

  # The switch's entry written, once it committed: the link's answer
  # whether this CYFR is open to joining is read afresh (`Sanctum.Link`).
  defp switched_on({:ok, %{kind: "wildcard"}} = written, instance) do
    :ok = Sanctum.Link.opened(instance)
    written
  end

  defp switched_on(result, _instance), do: result

  @doc """
  Turn the switch off: `*` goes, and nothing else is written
  (`Arca.Doors.switch_off/1`). Everyone who holds an allow of their own
  stays, and someone whose own allow was removed is out. Once it
  committed the link reads every peer again, ending those still joining
  by the switch alone (`Sanctum.Link.changed_all/1`);
  `{:error, :not_found}` when the switch is off already.
  """
  @spec switch_off(Prima.Instance.t()) :: :ok | {:error, :not_found | :not_owner | :unavailable}
  def switch_off(instance) do
    case Doors.switch_off(actor(instance)) do
      :ok ->
        :ok = Sanctum.Link.changed_all(instance)

      {:error, reason} when reason in [:not_found, :not_owner] ->
        {:error, reason}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  @doc """
  The allow of their own of a person `*` let in, written as they come in
  (`Arca.Doors.own_allow/2`), so the switch going off keeps them; one
  with an allow already is left as they are. The People page lists by
  that allow, so an allow written is told to the open pages once it
  committed (`Sanctum.Notify.people_changed/1`), and none is told of when
  nothing was written. `{:error, :unavailable}` when the store cannot
  answer.
  """
  @spec came_in(Prima.Instance.t(), String.t()) :: :ok | {:error, :unavailable}
  def came_in(instance, user_id) do
    case Doors.own_allow(actor(instance), user_id) do
      {:ok, true} -> Sanctum.Notify.people_changed(instance)
      {:ok, false} -> :ok
      {:error, _unwritten} -> {:error, :unavailable}
    end
  end

  @doc """
  Write an identifier allow, or turn a request or an allow of it into
  one, unless its row is a deny: one conditional write
  (`Arca.Doors.allow_unless_denied/3`), ordered against a deny's write, so
  it never turns a deny into an allow nor writes one beside a deny of the
  identifier's person, whichever committed first. An invitation's
  redemption writes it in its own transaction (`Sanctum.Invitations`) and
  rolls back on `{:error, :denied}`. `opts` and the label as `allow/5` writes them.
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
  Write a deny entry (or turn an existing allow / request into one): what
  a block writes, whoever asks for it. `kind` is `"person"` or
  `"identifier"`, and a person is denied by their account's identifier,
  read in the same transaction, so a block takes their allow whichever way
  it named them; an id that names no account here is written as it is.
  `opts` and the label as `allow/5` writes them. Refuses a platform
  administrator (`:platform_admin`), named by their person id or their
  identifier, and writes nothing when the store cannot answer (`:unavailable`).
  """
  @spec deny(Prima.Instance.t(), String.t(), String.t(), String.t() | nil, write_opts()) ::
          {:ok, entry()} | {:error, :platform_admin | :unavailable | term()}
  def deny(%Prima.Instance{} = instance, kind, value, added_by, opts \\ [])
      when kind in @deny_kinds do
    opts = Keyword.validate!(opts, [:note, :label])

    # A deny answers whatever request produced the row: the member who
    # asked is no longer who this entry is about.
    admins_locked(instance, fn marked? ->
      with {:ok, {kind, value}} <- by_account(instance, {kind, value}) do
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
      end
    end)
  end

  # Whom an entry names, by their account: a person by the identifier they
  # were admitted under, which never changes, and an id that names no
  # account here as it stands.
  defp by_account(instance, {"person", user_id} = named) do
    case Arca.PersonIdentities.get(actor(instance), user_id) do
      {:ok, %{identifier: identifier}} -> {:ok, {"identifier", identifier}}
      {:error, :not_found} -> {:ok, named}
      {:error, _unread} = unread -> unread
    end
  end

  defp by_account(_instance, named), do: {:ok, named}

  @doc """
  Delete the entry `id` while it is still of `effect` (`"allow"` or
  `"deny"`), the one its remover was shown, answering the entry as it
  stood when it was removed. An entry of the same id that turned into the
  other effect since (a deny written over an allow of the same value) is
  not removed and answers `:changed`. A deny of a person takes the allow of
  their account with it, in the same transaction: no allow is written while
  a deny names its account (`Arca.Doors.allow_unless_denied/3`), so that one
  stood before the block. Refuses the allow of a platform administrator's
  identifier (`:platform_admin`), as `deny/5` refuses a deny of them: the door has no
  exception for the administrator, so removing it would shut them out of
  their own CYFR. The entry and the mark are read inside the transaction
  that removes it. When the store cannot answer it removes nothing
  (`:unavailable`). The switch's `*` is refused (`:switch`): it is turned
  off by `switch_off/1`. Once a removal commits the link reads every peer
  again: an installation stands only while the door admits its person
  (`Arca.PairedClients.standing_install/2`), so the app of someone whose
  allow went is ended (`Sanctum.Link.changed_all/1`).

  `asked` holds what else the remover was shown, each read again in the
  same transaction and answered `{:changed, what}` with nothing removed
  when it is another thing now: `here:` whether a person holds the
  identifier an allow names (`:here`: someone waiting came in, or the
  other way), and `open:` whether anyone with the link may join
  (`:open`). A read of either the store does not answer removes nothing
  (`{:unread, what}`).
  """
  @spec remove(Prima.Instance.t(), String.t(), String.t(), map()) ::
          {:ok, entry()}
          | {:error,
             :not_found
             | :changed
             | {:changed, :here | :open}
             | {:unread, :here | :open}
             | :platform_admin
             | :switch
             | :unavailable
             | :not_owner}
  def remove(instance, id, effect, asked \\ %{})
      when is_binary(id) and effect in ["allow", "deny"] and is_map(asked) do
    with {:ok, entry} <- deleted(instance, id, Map.put(asked, :effect, effect)) do
      :ok = Sanctum.Link.changed_all(instance)
      {:ok, entry}
    end
  end

  # Reads the entry `id` and whether the person it names carries the mark,
  # decides, and deletes it, all in one transaction, whose write lock keeps
  # a concurrent allow out: only an entry still of the effect shown
  # (`:changed`), and never the switch (`:switch`).
  defp deleted(instance, id, which) do
    admins_locked(instance, fn marked? ->
      with {:ok, entry} <- Doors.lock(actor(instance), id),
           :ok <- deletable(entry, Map.put(which, :instance, instance), marked?),
           :ok <- Doors.delete(actor(instance), id),
           :ok <- allow_beside(instance, entry, marked?),
           do: {:ok, entry}
    end)
  end

  # The allow an older door left beside its deny of a person, taken with
  # that deny. An administrator's stays.
  defp allow_beside(instance, %{effect: "deny", kind: "person", value: user_id}, marked?) do
    with {:ok, {"identifier", identifier}} <- by_account(instance, {"person", user_id}),
         {:ok, %{effect: "allow"} = allow} <- find(instance, "identifier", identifier),
         :ok <- unmarked(allow, marked?) do
      Doors.delete(actor(instance), allow.id)
    else
      {:ok, _no_allow} -> :ok
      {:error, reason} when reason in [:not_found, :platform_admin] -> :ok
      {:error, _unread} = unread -> unread
    end
  end

  defp allow_beside(_instance, _entry, _marked?), do: :ok

  # An administrator's allow is refused first, whatever the remover was
  # shown: that refusal stands however the entry changes. The switch is
  # turned off by `switch_off/1`, which keeps everyone who holds an allow
  # of their own.
  defp deletable(%{kind: "wildcard"}, _which, _marked?), do: {:error, :switch}

  defp deletable(entry, which, marked?) do
    with :ok <- unmarked(entry, marked?),
         :ok <- as_shown(entry, which),
         :ok <- still(:here, which, fn -> here?(which.instance, entry) end),
         do: still(:open, which, fn -> open?(which.instance) end)
  end

  # What the remover was shown, read again here: the same, or what changed;
  # a read the store did not answer removes nothing (`{:unread, what}`),
  # never taken for a change.
  defp still(what, which, read) do
    case Map.fetch(which, what) do
      :error ->
        :ok

      {:ok, shown} ->
        case read.() do
          {:ok, ^shown} -> :ok
          {:ok, _other} -> {:error, {:changed, what}}
          :unread -> {:error, {:unread, what}}
        end
    end
  end

  # Whether the person holding the identifier an allow names is in: one
  # waiting has not come in, and one blocked or removed meanwhile is out.
  defp here?(instance, %{kind: "identifier", value: identifier}) do
    with {:ok, %{user_id: user_id}} <-
           Arca.PersonIdentities.lookup_identifier(actor(instance), identifier),
         {:ok, admitted?} <- Doors.admits(actor(instance), user_id) do
      {:ok, admitted?}
    else
      {:error, :not_found} -> {:ok, false}
      _unread -> :unread
    end
  end

  defp here?(_instance, _entry), do: {:ok, false}

  defp open?(instance) do
    case find(instance, "wildcard", "*") do
      {:ok, %{effect: "allow", status: "allowed"}} -> {:ok, true}
      {:ok, _entry} -> {:ok, false}
      {:error, :not_found} -> {:ok, false}
      {:error, _unread} -> :unread
    end
  end

  defp unmarked(%{effect: "allow", kind: "identifier", value: value}, marked?),
    do: if(marked?.({"identifier", value}), do: {:error, :platform_admin}, else: :ok)

  defp unmarked(_entry, _marked?), do: :ok

  defp as_shown(%{effect: effect}, %{effect: shown}) when effect != shown, do: {:error, :changed}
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
