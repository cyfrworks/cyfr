# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Tenancy.Users do
  @moduledoc """
  The people this server knows: each person is the plain map
  `Arca.Users` answers for their row.

  A row is written only by an admission (`Sanctum.Newcomer`), together
  with the person's identity row; the door, invited shared-thread seats
  and per-person preferences key off it. The person's identifier is on
  that identity row, never on the `users` row (`identifier/2`).
  `deny/2` and `allow/2` are the operator's eject and re-admit: a denied
  person loses their sessions and API keys, their own athanor is archived
  (nothing deleted), their seats in shared threads are removed, their
  pairs closed, and the invitations their identifier was still holding
  there are withdrawn;
  allowing them again reopens the
  door and the athanor, and leaves the revoked credentials revoked.

  ## What is decided here, and what is stored below

  The statements are `Arca.Users`'. What stays here is the deciding: what
  an eject costs the person, and what an unanswerable read should read
  as. A person is not a row inside an
  athanor — they exist before any athanor does and sit in several at once
  — so every call runs as the server (`Prima.Actor.system/0`), which is
  what `Arca.Users` requires and says why.
  """

  alias Sanctum.Tenancy.Athanors

  @typedoc "A person's row, as the plain map `Arca.Users` answers."
  @type user :: %{required(:id) => String.t(), optional(atom()) => term()}

  @doc """
  The person a person identifier names here, by their identity row
  (`Arca.PersonIdentities.lookup_identifier/2`).
  """
  @spec get_by_identifier(Prima.Instance.t(), String.t()) ::
          {:ok, user()} | {:error, :not_found | :database_error}
  def get_by_identifier(instance, identifier) when is_binary(identifier) do
    case Arca.PersonIdentities.lookup_identifier(server(instance), identifier) do
      {:ok, %{user_id: user_id}} -> get(instance, user_id)
      {:error, :not_found} -> {:error, :not_found}
      {:error, _unanswered} -> {:error, :database_error}
    end
  end

  @doc """
  The person's identifier (`per_…`), read from their identity row beside
  the `users` row (`Arca.PersonIdentities`), which the `users` row does not
  carry: `{:ok, identifier}`, or `{:error, :not_found}` for a person with
  no identity row.
  """
  @spec identifier(Prima.Instance.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, :not_found | :cross_tenant | :database_error}
  def identifier(instance, user_id) when is_binary(user_id) do
    with {:ok, row} <- Arca.PersonIdentities.get(server(instance), user_id),
         do: {:ok, row.identifier}
  end

  @spec get(Prima.Instance.t(), String.t()) ::
          {:ok, user()} | {:error, :not_found | :database_error}
  def get(instance, id), do: Arca.Users.get(server(instance), id)

  @doc """
  How a person is named to anyone, the one name every place that names a
  person reads: the name their users row shows them by
  (`Arca.Users.shown_name/1`), their display name, else `@` and the name
  their account holds at cyfr.run once this CYFR recorded it, else
  "someone". Never their email or their id: a row that cannot be read is
  "someone" too.

  Here rather than beside a caller because it is a fact about the `users`
  row, read by domains that must not depend on each other: the agent
  harness prefixing a turn's lines by who said them, a pair named after
  the other person, a canvas's stream to a reader CYFR does not run, and
  the console naming people.
  """
  @spec public_name(Prima.Instance.t(), String.t() | map() | nil) :: String.t()
  def public_name(_instance, nil), do: "someone"

  # A person's row already read (`Arca.Users.admitted/3`'s) names them alike.
  def public_name(_instance, %{} = user), do: Arca.Users.shown_name(user)

  def public_name(instance, user_id) when is_binary(user_id) do
    case get(instance, user_id) do
      {:ok, user} -> Arca.Users.shown_name(user)
      {:error, _unread} -> "someone"
    end
  end

  @doc """
  Whether `athanor_id` is this person's own athanor: the athanor row's
  `owner_user_id` names them.

  The one predicate behind "is the caller at home": a running chain reads
  notes across athanors only from there, and an assistant's line is the
  person's to say aloud only when it was said there. It reads the owner on
  the athanor's row, as the focus does (`Sanctum.Context.focus/2`), so the
  domains that ask it cannot drift from the row that answers. A store that
  cannot answer is false.
  """
  @spec own_athanor?(Prima.Instance.t(), String.t() | nil, String.t() | nil) :: boolean()
  def own_athanor?(instance, user_id, athanor_id)
      when is_binary(user_id) and is_binary(athanor_id) do
    match?({:ok, %{owner_user_id: ^user_id}}, Athanors.get(instance, athanor_id))
  end

  def own_athanor?(_instance, _user_id, _athanor_id), do: false

  @doc "The identity whose cyfr.run namespace this is, if any."
  @spec get_by_namespace(Prima.Instance.t(), String.t()) ::
          {:ok, user()} | {:error, :not_found | :database_error}
  def get_by_namespace(instance, namespace) when is_binary(namespace) and namespace != "",
    do: Arca.Users.get_by_namespace(server(instance), namespace)

  @doc """
  The people carrying the platform administrator's mark, oldest mark
  first. A roster that could not be read is its refusal, never nobody.
  """
  @spec platform_admins(Prima.Instance.t()) :: {:ok, [user()]} | {:error, term()}
  def platform_admins(instance), do: Arca.Users.platform_admins(server(instance))

  @doc """
  Mark the person `user` as a platform administrator, by the administrator
  `by` (`Arca.Users.set_platform_admin/4`), writing their identifier's
  allow in the same transaction, since a person admitted through `*` has
  none and every administrator's allow stays (`Sanctum.Door.Store.remove/3`).
  A deny of the person or of their identifier refuses it
  (`{:door, :denied}`), as one of a person with no account does
  (`:no_account`); `by` no longer able to act as an administrator is
  refused `:not_admin`.
  """
  @spec mark_platform_admin(Prima.Instance.t(), user(), String.t()) ::
          {:ok, user()} | {:error, term()}
  def mark_platform_admin(instance, %{id: user_id}, by) when is_binary(by) do
    with {:ok, identifier} <- account_identifier(instance, user_id),
         do:
           Arca.Users.set_platform_admin(server(instance), user_id, true,
             by: by,
             also: &admin_allowed(instance, &1, identifier, by)
           )
  end

  @doc """
  Clear the platform administrator's mark of `user`, by the administrator
  `by` (`Arca.Users.set_platform_admin/4`): the last administrator who
  can still act keeps the mark (`:last_admin`), and `by` no longer able to
  act as one is refused `:not_admin`. Their open sessions lose the
  capability once the context is next established (`Sanctum.Caller`'s
  memo).
  """
  @spec clear_platform_admin(Prima.Instance.t(), user(), String.t()) ::
          {:ok, user()} | {:error, term()}
  def clear_platform_admin(instance, %{id: user_id}, by) when is_binary(by),
    do:
      relinked(instance, Arca.Users.set_platform_admin(server(instance), user_id, false, by: by))

  # A person's standing changed once it committed: the link reads every
  # connected peer again (`Sanctum.Link.changed_all/1`), since their
  # installations stand on it, and the invitations they issued, which keep
  # the link open to joining, on their standing and mark. A mark given ends
  # no one's standing.
  defp relinked(instance, {:ok, _changed} = committed) do
    :ok = Sanctum.Link.changed_all(instance)
    committed
  end

  defp relinked(_instance, refused), do: refused

  defp account_identifier(instance, user_id) do
    case identifier(instance, user_id) do
      {:ok, identifier} -> {:ok, identifier}
      {:error, :not_found} -> {:error, :no_account}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Inside the marking, under the administrators' lock it took first: a
  # deny of the person or of their identifier, written under that same lock
  # (`Sanctum.Door.Store.deny/5`), is read once it committed. A person
  # the door does not admit now, removed after the question, is refused
  # (`:not_in`) where their allow would be written, under the lock a
  # removal takes too, so the mark never brings anyone back.
  defp admin_allowed(instance, %{id: user_id} = user, identifier, by) do
    with {:ok, false} <- Sanctum.Door.Store.denied(instance, user_id, identifier),
         {:ok, true} <- admitted_now(instance, user_id),
         {:ok, _entry} <-
           Sanctum.Door.Store.allow_unless_denied(instance, "identifier", identifier, by,
             note: "administrator",
             label: user[:namespace]
           ) do
      :ok
    else
      {:ok, true} -> {:error, {:door, :denied}}
      :not_in -> {:error, :not_in}
      {:error, :denied} -> {:error, {:door, :denied}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp admitted_now(instance, user_id) do
    case Arca.Doors.admits(server(instance), user_id) do
      {:ok, true} -> {:ok, true}
      {:ok, false} -> :not_in
      {:error, _unread} -> {:error, :unavailable}
    end
  end

  @doc """
  Everyone the server knows, newest first. A platform view, paged with
  `limit:` (default and ceiling `Arca.Users.max_page/0`) and `offset:`.
  """
  @spec list(Prima.Instance.t(), keyword()) :: [user()]
  def list(%Prima.Instance{} = instance, opts \\ []) do
    # Deliberate default: the operator's people page — a display read that
    # decides nothing; an outage renders an empty page, not a refusal.
    rows_or_empty(Arca.Users.list(server(instance), opts))
  end

  @doc """
  The names the people `user_ids` are shown by (`public_name/2`), read in
  one query, as `%{user_id => name}`; an id no row holds, or a read that
  fails, is "someone".
  """
  @spec public_names(Prima.Instance.t(), [String.t()]) :: %{String.t() => String.t()}
  def public_names(_instance, []), do: %{}

  def public_names(%Prima.Instance{} = instance, user_ids) when is_list(user_ids) do
    user_ids = Enum.uniq(user_ids)

    found =
      case Arca.Users.list(server(instance), order: :ids, ids: user_ids) do
        {:ok, rows} -> Map.new(rows, &{&1.id, Arca.Users.shown_name(&1)})
        {:error, _unread} -> %{}
      end

    Map.new(user_ids, &{&1, Map.get(found, &1, "someone")})
  end

  @doc """
  Everyone the server knows, a page at a time in id order: `limit:`
  (default and ceiling `Arca.Users.max_page/0`) people with ids greater
  than `after:`, the last id of the previous page. Walking the pages reads
  no one twice and everyone whose row predates the walk; a row written
  during the walk is read when its id sorts after the last page already
  read (a new person's time-ordered id does), and otherwise by the next
  walk. Answers `{:ok, rows}` or the store's refusal: a read that decides
  who may be named is never answered with nobody.
  """
  @spec list_by_id(Prima.Instance.t(), keyword()) :: {:ok, [user()]} | {:error, term()}
  def list_by_id(%Prima.Instance{} = instance, opts \\ []) when is_list(opts),
    do: Arca.Users.list(server(instance), Keyword.put(opts, :order, :id))

  @doc """
  Record the person's cyfr.run namespace once it is known. This row is what
  every request reads for it (`Sanctum.Namespace`), so the write drops the
  cached slug. It follows a registry's answer, so it is the holder's write
  alone (`Arca.Users.set_namespace/3`): a member whose slot was taken
  meanwhile is refused `:not_owner` and records nothing.
  """
  @spec set_namespace(Prima.Instance.t(), user(), String.t()) :: {:ok, user()} | {:error, term()}
  def set_namespace(_instance, %{namespace: ns} = user, ns), do: {:ok, user}

  def set_namespace(instance, %{id: user_id}, namespace) when is_binary(namespace) do
    with {:ok, updated} <- Arca.Users.set_namespace(server(instance), user_id, namespace) do
      Sanctum.Namespace.invalidate(instance, updated.id)
      {:ok, updated}
    end
  end

  @doc """
  The person's preferences document, as a map: `mode`, `theme`, and
  `handle_wanted`, the handle they chose and have not claimed yet
  (`PrismWeb.IdentityCard`).
  """
  @spec prefs(user()) :: map()
  def prefs(%{prefs: nil}), do: %{}

  def prefs(%{prefs: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  @doc """
  Merge `patch` into the person's preferences as the store holds them
  now, not as `user` was read, a key patched to `nil` removed: one locked
  read and write (`Arca.Users.merge_prefs/3`), so a concurrent write of
  another key is kept.
  """
  @spec put_prefs(Prima.Instance.t(), user(), map()) :: {:ok, user()} | {:error, term()}
  def put_prefs(instance, %{id: user_id}, patch) when is_map(patch),
    do: Arca.Users.merge_prefs(server(instance), user_id, patch)

  @doc """
  Eject a person from this server, as one transaction
  (`Arca.SecurityTransitions.deny_user/3`): mark them denied, revoke every
  session and API key they created, archive their own athanor (revoking
  its keys), and remove their seats in shared threads,
  archiving every pair they sit in and every shared thread they leave
  empty. A person carrying the platform administrator's mark is refused
  `:platform_admin`, read under the denial's own lock. Either all of it
  commits or none of it does, and a failure is answered, never reported
  as an eject: a member that does not hold its slot is answered
  `:not_owner` and changes nothing. The door entry that keeps them out is written by the
  caller (`Sanctum.Door.Store.deny/5`).

  After the commit, and only from what it returned: the removed sessions'
  established contexts are dropped and their revocation announced, the
  archived athanor's cached contexts are dropped and its
  archival is announced, every share the denial revoked announces it, and
  every roster the denial changed is told, the link's among them
  (`Sanctum.Link`), which ends what their installations hold open.
  Denying a person already
  denied re-runs the retirement and checks it. `while` is asked inside the
  transaction, before anything is written, whether the caller's reason to
  deny them still holds; its refusal is the answer, and nothing is written.

  Answers the person as the denial left them, with `ended`, how many of
  their live sessions and API keys this call ended: none for a person an
  earlier denial already took them from, and none for a session that had
  already expired; and with `invitations`, how many open invitations the
  denial withdrew: those they made and those open for their @name.
  """
  @spec deny(Prima.Instance.t(), user(), (-> :ok | {:error, term()})) ::
          {:ok, user()} | {:error, term()}
  def deny(instance, %{id: user_id} = user, while \\ fn -> :ok end) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         {:ok, change} <-
           Arca.SecurityTransitions.deny_user(server(instance), user_id,
             slot: slot,
             verify: fn _rows -> while.() end
           ) do
      Sanctum.Session.announce_revoked(instance, user_id, change.revoked_session_hashes, :denied)
      {:ok, _change} = relinked(instance, {:ok, change})
      Athanors.announce_archived(instance, change.archived_athanor_ids, change)
      Sanctum.Shares.announce_each(instance, nil, :revoked, change.revoked_share_ids)
      Sanctum.SharedThreads.announce_denied(instance, user_id, change)

      :telemetry.execute([:cyfr, :sanctum, :door, :denied], %{count: 1}, %{
        instance: instance,
        user_id: user_id,
        email: user.email
      })

      ended = change.live_sessions_ended + length(change.revoked_api_key_ids)

      {:ok,
       user
       |> standing(change.user)
       |> Map.merge(%{ended: ended, invitations: length(change.revoked_invitation_ids)})}
    end
  end

  @doc """
  End the standing of a person the door no longer admits
  (`Sanctum.Door.admit_person/2`), as one transaction
  (`Arca.SecurityTransitions.remove_user/3`): their sessions, the keys they
  created and their athanor's, their frame credentials, their device
  certificates and their seats in shared threads, with nothing else of
  theirs touched, so an invitation brings them back. A person the door
  admits again by then is left as they are.

  After the commit, and only from what it returned, as `deny/2` does: the
  removed sessions' and certificates' established contexts are dropped and
  their revocation announced, which ends their pages and their apps'
  sockets, every roster is told, the link's among them (`Sanctum.Link`),
  which ends what their installations hold open, and every thread they
  left is told.

  Answers how many of their live sessions and API keys this call ended.
  """
  @spec remove(Prima.Instance.t(), user()) :: {:ok, non_neg_integer()} | {:error, term()}
  def remove(instance, %{id: user_id}) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         {:ok, change} <-
           Arca.SecurityTransitions.remove_user(server(instance), user_id, slot: slot) do
      if change.transitioned do
        Sanctum.Session.announce_revoked(
          instance,
          user_id,
          change.revoked_session_hashes,
          :denied
        )

        {:ok, _change} = relinked(instance, {:ok, change})
        Sanctum.SharedThreads.announce_denied(instance, user_id, change)
      end

      {:ok, change.live_sessions_ended + length(change.revoked_api_key_ids)}
    end
  end

  @doc """
  Reverse `deny/2` at the door, as one transaction
  (`Arca.SecurityTransitions.allow_user/3`): the person may sign in again,
  their own athanor is reopened — subject to the server's athanor cap,
  whose refusal leaves them denied, as a member that does not hold its
  slot is answered `:not_owner` and leaves them denied. Revoked sessions
  and keys stay revoked, their platform administrator's mark stays
  cleared, and the shared-thread
  seats the deny removed are not restored — a thread's
  people add them again; a pair of theirs opens again, seated, when either
  of its two asks for it (`Arca.SharedThreads.pair/3`). A context read before the deny
  cannot issue a credential after this: the person's generation moved
  twice.
  """
  @spec allow(Prima.Instance.t(), user()) :: {:ok, user()} | {:error, term()}
  def allow(instance, %{id: user_id} = user) do
    with {:ok, slot} <- Arca.ControlPlane.member_slot(instance),
         {:ok, change} <-
           Arca.SecurityTransitions.allow_user(server(instance), user_id,
             slot: slot,
             verify: &restorable(instance, &1)
           ) do
      {:ok, _change} = relinked(instance, {:ok, change})
      {:ok, standing(user, change.user)}
    end
  end

  # Taking the place of an archived athanor back has to ask for it, or
  # archiving and reopening would be the way past `CYFR_MAX_ATHANORS`. The
  # count runs inside the transition, under the database's write lock
  # (`Arca.AthanorCensus`), so a reopen and a mint at the last place cannot
  # both land.
  defp restorable(instance, %{athanor: %{status: "archived"}}),
    do:
      Sanctum.Tenancy.Caps.check_counted(instance, :max_athanors, fn ->
        Athanors.count(instance)
      end)

  defp restorable(_instance, _rows), do: :ok

  # The caller's person, carrying the standing the transition committed.
  defp standing(%{} = user, %{} = committed) do
    %{
      user
      | status: committed.status,
        denied_at: committed.denied_at,
        security_generation: committed.security_generation
    }
  end

  # The row the person's id names is reread below and written as it
  # stands: nothing else the caller's map carries reaches the write.
  # A person is not a row inside an athanor: the row is written before any
  # athanor exists and read from every one the person sits in.
  defp server(instance), do: Prima.Actor.system(instance)

  defp rows_or_empty({:ok, rows}), do: rows
  defp rows_or_empty({:error, _}), do: []
end
