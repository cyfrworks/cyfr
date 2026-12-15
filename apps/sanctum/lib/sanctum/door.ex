# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Door do
  @moduledoc """
  The door: which people may sign in to this server.

  The door judges people, never a sign-in method, an email or a provider
  subject. A person is made only by an admission (`Sanctum.Newcomer`), and
  a sign-in method only unlocks a person who exists (`Sanctum.SignIn`), so
  what the door asks at every sign-in is about the person, by one rule
  the store holds as one query (`Arca.Doors.admitted_people/0`), which the
  people a person sees on this CYFR and a pair's check read too:

    * A person this server holds is admitted by `*` or by an allow naming
      their account's identifier (`per_…`), unless a deny names them or a
      denial marked their standing (`Sanctum.Tenancy.Users.deny/2`).
    * A person with no identity row names no account, and every person
      an admission makes is an account's: such a person stands on nothing
      and is refused, `:denied` when a deny names them, else
      `:not_allowed`, which records no request.

  The server allowlist (`Sanctum.Door.Store`) holds allows of an
  identifier or `*`, and denies of a person (their `usr_…` id) or an
  identifier, each read from its value by `entry/3`, the one reader of an
  entry's value. A deny wins over every allow, so a public door still has an
  eject; allowing that person again is an explicit operator act. A deny
  naming a platform administrator is refused where it is written
  (`Sanctum.Door.Store.deny/5`).

  A refusal the operator can undo leaves a trace: a remote person, or a
  remote newcomer, the door does not admit is recorded as a pending
  request naming their identifier, labelled with their name when it is
  known (the person's namespace, or the name the admission learned from
  the registry), which `door.requests` lists and `door.resolve` turns into
  an allow. A deny already has its answer, so
  it leaves none. Refusals carry no detail a stranger could use to
  enumerate the list.

  `{:error, :unavailable}` is the store failing to answer, which is
  neither a deny nor "not allowed": the door refuses on it without
  claiming either.
  """

  require Logger

  alias Sanctum.Door.Store

  # The page the users walk takes; `Users.list/2` caps at 500 either way.
  @page 500

  # What a value the registry could hold no name by is answered.
  @not_a_name "That is not a name here: type it as its person spells it, in lowercase letters, " <>
                "digits and single hyphens"

  @type verdict :: {:ok, :allowed} | {:error, :denied | :not_allowed | :unavailable}

  @doc """
  Whether the person `user` (their `users` row, as a map) may sign in now
  (the module doc). No side effect: a sign-in path that acts on the answer
  asks `sign_in/2`.
  """
  @spec admit_person(Prima.Instance.t(), %{
          required(:id) => String.t(),
          optional(atom()) => term()
        }) :: verdict()
  def admit_person(instance, %{id: user_id}) when is_binary(user_id) do
    case Arca.Doors.admits(Prima.Actor.system(instance), user_id) do
      {:ok, true} -> {:ok, :allowed}
      {:ok, false} -> refusal(instance, user_id)
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # Why the door refuses a person it does not admit: `:denied` when a
  # deny names them, else `:not_allowed`. Which entries admit is the
  # one rule `Arca.Doors.admitted_people/0` holds; this reads only the
  # sentence.
  defp refusal(instance, user_id) do
    with {:ok, %{identifier: identifier}} <- identity(instance, user_id),
         :no <- deny_arm(instance, user_id, identifier),
         do: {:error, :not_allowed}
  end

  @doc """
  Whether a remote newcomer, no person here yet, named by the identifier
  their CYFR sign-in verified, may be admitted: no deny names the
  identifier, and `*` or an allow names it. No side effect.
  """
  @spec admit_identifier(Prima.Instance.t(), String.t()) :: verdict()
  def admit_identifier(instance, identifier) when is_binary(identifier) do
    with :no <- deny_arm(instance, nil, identifier), :no <- remote_arms(instance, identifier) do
      {:error, :not_allowed}
    end
  end

  @doc """
  `admit_person/2` at a sign-in: a refusal is audited, a remote person
  the door does not admit leaves a request naming their identifier, and
  the refusal travels as `{:error, {:door, reason}}`.
  """
  @spec sign_in(Prima.Instance.t(), %{required(:id) => String.t(), optional(atom()) => term()}) ::
          {:ok, :allowed} | {:error, {:door, atom()}}
  def sign_in(instance, %{id: user_id} = user) when is_binary(user_id) do
    case admit_person(instance, user) do
      {:ok, :allowed} ->
        {:ok, :allowed}

      {:error, reason} ->
        identifier =
          case identity(instance, user_id) do
            {:ok, %{identifier: identifier}} -> identifier
            _unread -> nil
          end

        refused(instance, reason, user_id, identifier, user[:namespace])
    end
  end

  @doc """
  `admit_identifier/2` at a remote newcomer's sign-in, refusing as
  `sign_in/2` does; `name`, the name the account holds or `nil`, labels
  the request a refusal leaves.
  """
  @spec sign_in_identifier(Prima.Instance.t(), String.t(), String.t() | nil) ::
          {:ok, :allowed} | {:error, {:door, atom()}}
  def sign_in_identifier(instance, identifier, name) when is_binary(identifier) do
    case admit_identifier(instance, identifier) do
      {:ok, :allowed} -> {:ok, :allowed}
      {:error, reason} -> refused(instance, reason, nil, identifier, name)
    end
  end

  @doc """
  Would an invite of the person identifier `identifier` (`per_…`) admit
  that person on their first CYFR sign-in? `admit_identifier/2`'s answer,
  with an identifier the store could not be asked about not admitted, so
  the invite queues a request the operator can resolve rather than going
  out as if the door were open.
  """
  @spec identifier_admitted?(Prima.Instance.t(), String.t()) :: boolean()
  def identifier_admitted?(instance, identifier) when is_binary(identifier),
    do: match?({:ok, :allowed}, admit_identifier(instance, identifier))

  @doc """
  Ask the door about everyone it has already let in, and eject whoever it
  would refuse now.

  Removing an allow entry — `*` most of all — closes the door, but the
  sessions and keys it issued outlive it by up to their whole TTL. Rather
  than work out which entry admitted whom, this re-asks `admit_person/2`
  for every person the server knows: it is the same decision, made by the
  same function, so the door cannot mean one thing at sign-in and another
  here.

  What it takes is what the door issued: sessions and API keys. What it
  leaves is standing — nothing is archived and no membership is touched.
  That is the difference between closing a door and denying a person
  (`Sanctum.Tenancy.Users.deny/2`, which does both).

  Answers what the walk did, each part of it:

    * `signed_out`, how many people this walk ended a live session or a
      key of, a person it had nothing left to take from not among them;
    * `failed`, each person whose sign-out did not all happen, by id: with
      the store's refusal when their sessions could not be ended, or
      `{:keys_kept, sessions, refusal}` when their keys could not be
      retired after `sessions` live sessions of theirs were (a person
      whose sessions ended is among `signed_out` too);
    * `unchecked`, how many people the door could not be asked about,
      who stay signed in until it is asked again;
    * `unread`, whether a page of the people could not be read, so the
      people after it were not asked about either and how many they are
      is not known.

  Rare and operator-triggered, so the full walk is affordable.
  """
  @spec reconcile(Prima.Instance.t()) ::
          {:ok,
           %{
             signed_out: non_neg_integer(),
             failed: [{String.t(), term()}],
             unchecked: non_neg_integer(),
             unread: boolean()
           }}
  def reconcile(instance) do
    {:ok, eject_refused(instance, nil, %{signed_out: 0, failed: [], unchecked: 0, unread: false})}
  end

  # In id order, each page after the last person the previous one visited,
  # ejected or not: a sign-in during the walk changes no one's place in it.
  defp eject_refused(instance, after_id, walked) do
    case Sanctum.Tenancy.Users.list_by_id(instance, limit: @page, after: after_id) do
      {:ok, []} ->
        walked

      {:ok, users} ->
        walked = Enum.reduce(users, walked, &tally(&2, eject_if_refused(instance, &1)))

        # A page short of the limit is the last one; anything else and the
        # walk continues, because ejecting does not remove the rows.
        if length(users) < @page,
          do: walked,
          else: eject_refused(instance, List.last(users).id, walked)

      # An outage is not a refusal: the people not yet asked about stay
      # admitted, the next reconcile asks again, and the answer says that
      # they were not asked, how many not being known.
      {:error, _unanswered} ->
        Logger.warning(
          "[Sanctum.Door] the people after #{inspect(after_id)} could not be read " <>
            "(the store did not answer) — leaving them admitted"
        )

        %{walked | unread: true}
    end
  end

  defp tally(walked, :signed_out), do: %{walked | signed_out: walked.signed_out + 1}
  defp tally(walked, :unchecked), do: %{walked | unchecked: walked.unchecked + 1}

  defp tally(walked, {:failed, user_id, {:keys_kept, sessions, _refused} = reason})
       when sessions > 0,
       do: %{
         walked
         | signed_out: walked.signed_out + 1,
           failed: walked.failed ++ [{user_id, reason}]
       }

  defp tally(walked, {:failed, user_id, reason}),
    do: %{walked | failed: walked.failed ++ [{user_id, reason}]}

  defp tally(walked, :untouched), do: walked

  # A person the door would refuse now loses what it issued them; they are
  # signed out when this ended a live session or a key of theirs. A
  # revocation the store refused is said, never counted, and so is the
  # half of one that did happen.
  defp eject_if_refused(instance, user) do
    case admit_person(instance, user) do
      {:ok, :allowed} ->
        :untouched

      # An outage is not a refusal. Ejecting on one would take every
      # session and key on the server the first time the store blinked.
      # The walk leaves them, counts them as not checked, and the next
      # reconcile asks again.
      {:error, :unavailable} ->
        Logger.warning(
          "[Sanctum.Door] #{user.id} could not be asked about (the door store did not " <>
            "answer) — leaving them admitted"
        )

        :unchecked

      {:error, reason} ->
        Logger.info("[Sanctum.Door] #{user.id} no longer admitted (#{reason}) — ejecting")
        eject(instance, user)
    end
  end

  # Sessions first, then keys: two writes, each said for what it did.
  defp eject(instance, user) do
    with {:ok, sessions} <-
           refused_as(Sanctum.Session.revoke_all_for_user(instance, user.id), user),
         {:ok, keys} <-
           refused_as(Sanctum.ApiKey.revoke_all_created_by(instance, user.id), user, sessions) do
      if sessions + keys > 0, do: :signed_out, else: :untouched
    end
  end

  defp refused_as(revoked, user, sessions \\ nil)
  defp refused_as({:ok, count}, _user, _sessions), do: {:ok, count}

  defp refused_as({:error, refused}, user, nil) do
    Logger.error("[Sanctum.Door] #{user.id} could not be signed out: #{inspect(refused)}")
    {:failed, user.id, refused}
  end

  defp refused_as({:error, refused}, user, sessions) do
    Logger.error("[Sanctum.Door] #{user.id}'s API keys could not be retired: #{inspect(refused)}")
    {:failed, user.id, {:keys_kept, sessions, refused}}
  end

  @doc """
  The allowlist entry `value` names for `effect` (`"allow"` or `"deny"`),
  as `{:ok, kind, value, label}`, read as the `door` tool writes it
  (`Sanctum.Providers.Door`): `*` is the wildcard, a person identifier's
  shape (`per_` and 64 hexadecimal digits) an identifier, a person's own
  id (`usr_…`) a person, and any other value a handle, with its `@` or
  without: the identifier the registry answers for it
  (`Sanctum.Handle.identifier/2`), labelled with the handle. An allow
  names an identifier or `*`; a deny a person or an identifier. A value
  that is no name, or of a kind the effect does not take, is refused in
  the door's own words (`{:invalid_argument, sentence}`). It writes
  nothing, so a page asks it before it asks a person to confirm.
  """
  @spec entry(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, String.t(), String.t(), String.t() | nil} | {:error, term()}
  def entry(instance, value, effect) when is_binary(value) do
    value = String.trim(value)

    case kind_for(value) do
      nil -> named(instance, String.trim_leading(value, "@"))
      kind -> with :ok <- taken(kind, effect), do: {:ok, kind, value, nil}
    end
  end

  defp named(instance, handle) do
    case Sanctum.Handle.identifier(instance, handle) do
      {:ok, identifier} -> {:ok, "identifier", identifier, handle}
      {:error, {:invalid_argument, _not_a_handle}} -> {:error, {:invalid_argument, @not_a_name}}
      {:error, _reason} = refused -> refused
    end
  end

  @doc "The one refusal a stranger sees, whichever branch refused (`Prima.Refusal`'s)."
  @spec refusal_message() :: String.t()
  def refusal_message, do: Prima.Refusal.message({:door, :denied})

  # The person's identity row, which names their account's identifier. A
  # person with no row names none.
  defp identity(instance, user_id) do
    case Arca.PersonIdentities.get(Prima.Actor.system(instance), user_id) do
      {:ok, identity} -> {:ok, identity}
      {:error, :not_found} -> {:ok, %{identifier: nil}}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The stored door, in the order the entries outrank each other: a deny
  # beats `*`, `*` beats an identifier allow. A lookup the store could not
  # answer stops the walk there rather than falling through to the next
  # arm, which would read an outage as "nothing admits you".
  defp deny_arm(instance, user_id, identifier) do
    case Store.denied(instance, user_id, identifier) do
      {:ok, true} -> {:error, :denied}
      {:ok, false} -> :no
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp remote_arms(instance, identifier) do
    with :no <- admits(Store.wildcard(instance)),
         do: admits(Store.allowed(instance, "identifier", identifier))
  end

  defp admits({:ok, true}), do: {:ok, :allowed}
  defp admits({:ok, false}), do: :no
  defp admits({:error, :unavailable}), do: {:error, :unavailable}

  defp refused(instance, reason, user_id, identifier, name) do
    :telemetry.execute([:cyfr, :sanctum, :door, :refused], %{count: 1}, %{
      instance: instance,
      user_id: user_id,
      identifier: identifier,
      reason: reason
    })

    record_request(instance, reason, identifier, name)
    {:error, {:door, reason}}
  end

  # A refusal the operator can act on: only `:not_allowed` of an identifier.
  # A `:denied` refusal already has its answer, and writing a request for
  # it would offer to undo a deny by approving it.
  defp record_request(instance, :not_allowed, identifier, name) when is_binary(identifier) do
    case Store.request(instance, "identifier", identifier, identifier,
           note: "refused at sign-in",
           label: name
         ) do
      {:ok, :created, _} -> Sanctum.Notify.allowlist_request(instance, identifier)
      _ -> :ok
    end
  end

  defp record_request(_instance, _reason, _identifier, _name), do: :ok

  # The kind a value is by its shape alone; nil for one to read as a name.
  defp kind_for("*"), do: "wildcard"

  defp kind_for(value) do
    cond do
      Prima.Identity.Encoding.identifier?(value) -> "identifier"
      Prima.PersonId.person?(value) -> "person"
      true -> nil
    end
  end

  # Whether `effect` takes an entry of `kind` (`entry/3`).
  defp taken(kind, effect) do
    if kind in Arca.Doors.kinds(effect),
      do: :ok,
      else: {:error, {:invalid_argument, refused_kind(kind, effect)}}
  end

  defp refused_kind("person", "allow"),
    do:
      "An allow names an account by its identifier (per_…) or name (@name), or *, never a " <>
        "person's own id (usr_…); removing a deny lets a person back in"

  defp refused_kind("wildcard", "deny"),
    do: "Remove the * entry instead of denying it"
end
