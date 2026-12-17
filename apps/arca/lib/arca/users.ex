# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Users do
  @moduledoc """
  Person rows (`Arca.Schemas.User`).

  ## Why none of this is athanor-scoped

  A person is not a row inside an athanor. They exist before any athanor
  does — the row is written by their admission, before their athanor is
  minted, and the athanor names its owner, not the other way round.
  Scoping these reads to an athanor would make sign-in impossible
  and would answer "not on this server" for every person outside the
  caller's athanor.

  So every function here is a cross-tenant read or write and says so in
  its head: it matches `scope: :platform` and refuses an athanor-scoped
  actor with `{:error, :cross_tenant}`. `Prima.Actor.system/1` is the
  server's own actor, which is what the door, sign-in and tenancy
  resolution act as. Who may see a person, and which of these rows they
  may act on, is decided above this layer.

  Nothing that belongs to Ecto crosses the boundary: a person is answered
  as a plain map (`Arca.Data`). A refusal is
  `:conflict` (a unique index — a concurrent admission won it, so the
  loser re-reads), `{:invalid, %{field => [message]}}`, `:not_found`,
  `:cross_tenant`, `:database_error` or `:instance_closed`.
  """

  import Ecto.Query, only: [from: 2, dynamic: 2]

  alias Arca.Schemas.{DirectoryHead, PersonIdentity, User}

  @type refusal :: {:error, :cross_tenant | :database_error | :instance_closed}
  @type write_refusal ::
          {:error, :conflict | {:invalid, %{atom() => [String.t()]}} | :database_error}

  @max_page 500

  @doc "The ceiling on one page of people, which is also its default."
  @spec max_page() :: pos_integer()
  def max_page, do: @max_page

  @doc "The person this id names."
  @spec get(Prima.Actor.t(), String.t()) :: {:ok, map()} | {:error, :not_found} | refusal()
  def get(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) and id != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.get", fn -> found(Arca.Repo.get(User, id)) end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{scope: :platform}, _id), do: {:error, :not_found}
  def get(%Prima.Actor{}, _id), do: {:error, :cross_tenant}

  @doc "The person whose cyfr.run namespace this is, if any."
  @spec get_by_namespace(Prima.Actor.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found} | refusal()
  def get_by_namespace(%Prima.Actor{scope: :platform} = actor, namespace)
      when is_binary(namespace) and namespace != "" do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.get_by_namespace", fn ->
      found(Arca.Repo.get_by(User, namespace: namespace))
    end)
    |> Arca.Data.project()
  end

  def get_by_namespace(%Prima.Actor{}, _namespace), do: {:error, :cross_tenant}

  @doc """
  Everyone the server knows, a page at a time, `limit:` people to a page
  (default and ceiling `max_page/0`).

  By default the most recently seen first, paged with `offset:`: a
  display order, in which a sign-in between two pages moves people from
  one page to another. `order: :id` pages in id order instead, `after:`
  naming the last id of the previous page (only greater ids follow), so a
  walk of every page reads no one twice and everyone whose row predates
  the walk; a row written during it is read when its id sorts after the
  last page already read, and otherwise by the next walk.
  """
  @spec list(Prima.Actor.t(), keyword()) :: {:ok, [map()]} | refusal()
  def list(actor, opts \\ [])

  def list(%Prima.Actor{scope: :platform} = actor, opts) when is_list(opts) do
    limit = opts |> Keyword.get(:limit, @max_page) |> min(@max_page) |> max(1)
    query = page_query(Keyword.get(opts, :order), opts, limit)

    Arca.Repo.Errors.on_file(actor, "Arca.Users.list", fn -> {:ok, Arca.Repo.all(query)} end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _opts), do: {:error, :cross_tenant}

  defp page_query(:ids, opts, _limit) do
    ids = Keyword.fetch!(opts, :ids)
    from(u in User, where: u.id in ^ids, order_by: [asc: u.id])
  end

  defp page_query(nil, opts, limit) do
    offset = opts |> Keyword.get(:offset, 0) |> max(0)

    from(u in User,
      order_by: [desc: u.last_seen_at, asc: u.id],
      limit: ^limit,
      offset: ^offset
    )
  end

  # Keyset paging: ids are unique, so the order is total and a person is
  # on exactly one page.
  defp page_query(:id, opts, limit) do
    query = from(u in User, order_by: [asc: u.id], limit: ^limit)

    case Keyword.get(opts, :after) do
      nil -> query
      after_id when is_binary(after_id) -> from(u in query, where: u.id > ^after_id)
    end
  end

  @doc """
  Record `namespace`, the registry's personal namespace for the person
  `user_id` names, as a write only the control plane's holder makes
  (`Arca.Repo.owned/3`): it follows a registry's answer, and a server
  whose slot was taken while the registry answered writes nothing
  (`{:error, :not_owner}`).
  """
  @spec set_namespace(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, :not_found | :not_owner} | refusal() | write_refusal()
  def set_namespace(%Prima.Actor{scope: :platform} = actor, user_id, namespace)
      when is_binary(user_id) and user_id != "" and is_binary(namespace) do
    Arca.Repo.owned(actor.instance, "Arca.Users.set_namespace", fn ->
      with {:ok, user} <- found(Arca.Repo.get(User, user_id)) do
        user
        |> User.update_changeset(%{namespace: namespace, updated_at: DateTime.utc_now()})
        |> Arca.Repo.update()
        |> settled()
      end
    end)
  end

  def set_namespace(%Prima.Actor{scope: :platform}, _user_id, _namespace),
    do: {:error, :not_found}

  def set_namespace(%Prima.Actor{}, _user_id, _namespace), do: {:error, :cross_tenant}

  @doc "The active people carrying the platform administrator's mark, oldest mark first."
  @spec platform_admins(Prima.Actor.t()) :: {:ok, [map()]} | refusal()
  # arca:unscoped-ok the platform administrators are the instance's, held by no athanor.
  def platform_admins(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.platform_admins", fn ->
      {:ok, Arca.Repo.all(from(u in admins(), order_by: [asc: u.platform_admin_at, asc: u.id]))}
    end)
    |> Arca.Data.project()
  end

  def platform_admins(%Prima.Actor{}), do: {:error, :cross_tenant}

  @doc """
  The name a person is shown by, from their users row: their display
  name, else `@` and the name their account holds at cyfr.run once this
  CYFR recorded it (`namespace`), else "someone"; never their email or
  their id. The rule every place that names a person reads, through
  `Sanctum.Tenancy.Users.public_name/2`; `admitted/3` matches typed text
  against the same name in the store (`shown_name_holds/1`).
  """
  @spec shown_name(map()) :: String.t()
  def shown_name(%{display_name: name}) when is_binary(name) and name != "", do: name
  def shown_name(%{namespace: name}) when is_binary(name) and name != "", do: "@" <> name
  def shown_name(_row), do: "someone"

  @doc """
  The people the door admits to this CYFR but `user_id`
  (`Arca.Doors.admitted_people/0`, the door's own rule), each as `%{id,
  display_name, namespace}`, in id order, at most `max_page/0`, and how
  many more it admits beyond them (`more`): what a person reads of who
  else is here (`Sanctum.SharedThreads.people_here/3`), never an address.
  With `name`, text a person typed, only those whose name
  (`shown_name/1`) holds it, letters in either case, bounded and counted
  alike; nil or blank text narrows nothing.
  """
  @spec admitted(Prima.Actor.t(), String.t(), String.t() | nil) ::
          {:ok, %{people: [map()], more: non_neg_integer()}} | refusal()
  def admitted(actor, user_id, name \\ nil)

  # arca:unscoped-ok the people admitted to this CYFR are the instance's, held by no athanor.
  def admitted(%Prima.Actor{scope: :platform} = actor, user_id, name) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.admitted", fn ->
      others =
        from([person: u] in Arca.Doors.admitted_people(),
          where: u.id != ^user_id,
          where: ^named(name)
        )

      people =
        Arca.Repo.all(
          from([person: u] in others,
            order_by: [asc: u.id],
            limit: @max_page,
            select: %{id: u.id, display_name: u.display_name, namespace: u.namespace}
          )
        )

      more =
        if length(people) < @max_page,
          do: 0,
          else: Arca.Repo.aggregate(others, :count) - length(people)

      {:ok, %{people: people, more: max(more, 0)}}
    end)
  end

  def admitted(%Prima.Actor{}, _user_id, _name), do: {:error, :cross_tenant}

  defp named(name) when is_binary(name) do
    case String.trim(name) do
      "" -> dynamic([], true)
      text -> shown_name_holds(text)
    end
  end

  defp named(nil), do: dynamic([], true)

  # `shown_name/1` in the store, over the binding `:person`, holding
  # `text`: ASCII letters folded to lower case on both sides, by SQLite's
  # `lower/1`, which folds ASCII alone, and `%`, `_` and `\\` escaped so
  # no character of the text is a pattern.
  defp shown_name_holds(text) do
    pattern =
      text
      |> String.downcase(:ascii)
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    dynamic(
      [person: u],
      fragment(
        "lower(CASE WHEN coalesce(?, '') <> '' THEN ? WHEN coalesce(?, '') <> '' THEN '@' || ? ELSE 'someone' END) LIKE ? ESCAPE '\\'",
        u.display_name,
        u.display_name,
        u.namespace,
        u.namespace,
        ^("%" <> pattern <> "%")
      )
    )
  end

  @doc false
  # Whether each of `user_ids` is a person the door admits now (the
  # door's own rule, `Arca.Doors.admitted_people/0`), read inside the
  # caller's transaction: a pair's, after it locked the people
  # (`Arca.SharedThreads.pair/3`), so a denial waits for it or is read by
  # it, and the pair is made only by what the door says in the statement
  # that decides it.
  @spec admitted!([String.t()]) :: boolean()
  # arca:unscoped-ok a person is no athanor's; people are read by their own ids.
  # arca:db-raise-ok a step inside the caller's transaction.
  def admitted!(user_ids) when is_list(user_ids) do
    Arca.Repo.Errors.bound!()
    ids = Enum.uniq(user_ids)

    Arca.Repo.aggregate(
      from([person: u] in Arca.Doors.admitted_people(), where: u.id in ^ids),
      :count
    ) == length(ids)
  end

  # Fixed at compile time: one key for the server.
  @admins_lock :erlang.phash2("arca:platform_admins")

  @doc """
  Take the administrators' lock for the rest of the enclosing transaction
  (`Arca.Repo.transaction_lock/1`): the write lock every writing
  transaction already holds. Raises outside a transaction.

  Every act that reads who carries the platform administrator's mark in
  order to change it or to decide by it takes this one lock before it
  reads: a marking or a clearing (`set_platform_admin/4`, and so the
  marking's own check of a deny and its allow), the door's deny and
  removal (`with_admins_locked/2`), a denial
  (`Arca.SecurityTransitions.deny_user/3`), the record of an account its
  account service answered gone (`Arca.DirectoryHeads.gone/2`), which
  changes who can still act, and the consumption of a platform
  administrator's confirmation (`Arca.PendingConfirmations.consume/4`),
  which reads whether its person still can (`acting_admin?/1`). Under it the set of administrators and their
  standing cannot change, so it is counted once, and no order among
  people's rows is needed for it.

  It is taken before any person's or door entry's row; no holder of this
  lock takes the census lock (`Arca.AthanorCensus`) after it.
  """
  @spec lock_admins() :: :ok
  # arca:db-raise-ok raises outside a transaction, as its doc says; its caller holds one
  def lock_admins, do: Arca.Repo.transaction_lock(@admins_lock)

  @doc """
  Write the platform administrator's mark on the person `user_id` names
  (`mark?` true) or clear it (false), as one transaction only the control
  plane's holder runs (`Arca.Repo.owned/3`), under the administrators'
  lock (`lock_admins/0`), so two changes never each count the other's
  administrator and leave none: clearing the mark of the last
  administrator who can still act is refused `:last_admin`. An
  administrator who can still act is active, marked, and holds no account
  this CYFR has read gone at its account service (`Arca.DirectoryHeads`,
  `gone_at`): the record of a closure is taken under the same lock, so a
  change of the mark is decided before or after it, never beside it. `by:`
  (required) is the administrator who asks, read under that lock: one who
  can no longer act is refused `:not_admin`. Or it is `{:setup, digest}`,
  a setup token's digest, which marks (never clears) the person in place of
  an administrator's ask when the token admits, spending it in this
  transaction (`Arca.InstallationClaims.spend!/1`), and is refused
  `:setup_closed` otherwise. Only an active person is
  marked (`:not_active`); marking a marked person, or clearing an unmarked
  one, changes nothing. `also:`, a function of the person's row run last
  in the transaction, answers `:ok` or `{:error, reason}`, which rolls the
  change back: marking writes the person's allow beside the mark.
  """
  @spec set_platform_admin(Prima.Actor.t(), String.t(), boolean(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_found
             | :not_active
             | :last_admin
             | :not_admin
             | :setup_closed
             | :not_owner
             | term()}
          | refusal()
  def set_platform_admin(actor, user_id, mark?, opts \\ [])

  def set_platform_admin(%Prima.Actor{scope: :platform} = actor, user_id, mark?, opts)
      when is_binary(user_id) and is_boolean(mark?) and is_list(opts) do
    by = Keyword.fetch!(opts, :by)
    also = Keyword.get(opts, :also, fn _user -> :ok end)

    Arca.Repo.owned(actor.instance, "Arca.Users.set_platform_admin", fn ->
      :ok = lock_admins()
      marked = Arca.Repo.all(from(u in admins(), select: u.id))

      with :ok <- acting(by, mark?, marked),
           {:ok, user} <- found(Arca.Repo.get(User, user_id)),
           :ok <- markable(user, mark?, marked),
           {:ok, user} <- marked(user, mark?),
           :ok <- also_ran(also.(Arca.Data.project(user))) do
        {:ok, user}
      end
    end)
  end

  def set_platform_admin(%Prima.Actor{}, _user_id, _mark?, _opts), do: {:error, :cross_tenant}

  defp admins,
    do: from(u in User, where: not is_nil(u.platform_admin_at) and u.status == "active")

  @doc false
  @spec acting_admin?(String.t()) :: boolean()
  # Whether `user_id` is an administrator who can still act, as a
  # marking reads its `by:` (`set_platform_admin/4`): read in the caller's
  # transaction, which took the administrators' lock first
  # (`lock_admins/0`), so no marking, clearing or closure commits between
  # this read and the caller's commit.
  # arca:db-raise-ok a step inside the caller's transaction
  # arca:unscoped-ok the platform administrators are the instance's, held by no athanor.
  def acting_admin?(user_id) when is_binary(user_id) do
    Arca.Repo.Errors.bound!()

    marked = Arca.Repo.all(from(u in admins(), where: u.id == ^user_id, select: u.id))
    user_id in standing(marked)
  end

  # The administrator who asks is read under the lock the change holds, so
  # one whose mark was cleared, or whose account was read gone, since their
  # session last read it changes nothing.
  # A setup token in place of an administrator marks and never clears.
  defp acting({:setup, digest}, true, _marked), do: Arca.InstallationClaims.spend!(digest)
  defp acting({:setup, _digest}, false, _marked), do: {:error, :not_admin}

  defp acting(by, _mark?, marked),
    do: if(by in standing(marked), do: :ok, else: {:error, :not_admin})

  defp markable(%User{status: "active"}, true, _marked), do: :ok
  defp markable(%User{}, true, _marked), do: {:error, :not_active}

  defp markable(%User{id: id}, false, marked) do
    if id in marked and standing(marked -- [id]) == [], do: {:error, :last_admin}, else: :ok
  end

  # Of `user_ids`, those who can still act: none whose account this CYFR
  # has read gone at its account service.
  defp standing([]), do: []

  defp standing(user_ids) do
    gone =
      Arca.Repo.all(
        from(p in PersonIdentity,
          join: h in DirectoryHead,
          on: h.identifier == p.identifier,
          where: p.user_id in ^user_ids and not is_nil(h.gone_at),
          select: p.user_id
        )
      )

    user_ids -- gone
  end

  defp marked(%User{platform_admin_at: %DateTime{}} = user, true), do: {:ok, user}
  defp marked(%User{platform_admin_at: nil} = user, false), do: {:ok, user}

  # The mark is written past the changeset, which keeps it read-only for
  # every other write, as the installation's first person is born with it.
  defp marked(%User{} = user, mark?) do
    now = DateTime.utc_now()

    user
    |> Ecto.Changeset.change(platform_admin_at: if(mark?, do: now), updated_at: now)
    |> Arca.Repo.update()
    |> settled()
  end

  @doc """
  Run `write` as one transaction only the control plane's holder runs
  (`Arca.Repo.owned/3`), under the administrators' lock (`lock_admins/0`),
  taken before `write` reads anything. `write` gets `marked?`, which
  answers whether the person `{kind, value}` names, by their id
  (`"person"`) or their account's identifier (`"identifier"`), carries
  the platform administrator's mark (a value that names nobody here does
  not); it answers `{:ok, value}` or `{:error, reason}`, which rolls it
  back.

  The door's writes that can shut a person out decide in it: a deny, and
  a removal, which reads its entry inside it. No marking commits between
  their read of the mark and their write, so an administrator's allow is
  never removed and an administrator is never denied.
  """
  @spec with_admins_locked(
          Prima.Actor.t(),
          (({String.t(), String.t()} -> boolean()) -> {:ok, term()} | {:error, term()})
        ) :: {:ok, term()} | {:error, :not_owner | term()} | refusal()
  def with_admins_locked(%Prima.Actor{scope: :platform} = actor, write)
      when is_function(write, 1) do
    Arca.Repo.owned(actor.instance, "Arca.Users.with_admins_locked", fn ->
      :ok = lock_admins()
      write.(&marked?/1)
    end)
  end

  def with_admins_locked(%Prima.Actor{}, _write), do: {:error, :cross_tenant}

  defp marked?({kind, value}) when kind in ["person", "identifier"] and is_binary(value) do
    Arca.Repo.exists?(from(u in named(kind, value), where: not is_nil(u.platform_admin_at)))
  end

  defp named("person", user_id), do: from(u in User, where: u.id == ^user_id)

  defp named("identifier", identifier) do
    holder = from(p in PersonIdentity, where: p.identifier == ^identifier, select: p.user_id)
    from(u in User, where: u.id in subquery(holder))
  end

  @doc """
  Write `attrs` over the person `user_id` names, as the row reads now.
  `updated_at` is stamped here. The standing columns (`status`,
  `denied_at`, `security_generation`) are refused as read-only:
  `Arca.SecurityTransitions` alone moves them.
  """
  @spec update(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()} | {:error, :not_found} | refusal() | write_refusal()
  def update(%Prima.Actor{scope: :platform} = actor, user_id, attrs)
      when is_binary(user_id) and user_id != "" and is_map(attrs) do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.update", fn ->
      with {:ok, user} <- found(Arca.Repo.get(User, user_id)) do
        user
        |> User.update_changeset(Map.put(Map.new(attrs), :updated_at, DateTime.utc_now()))
        |> Arca.Repo.update()
        |> settled()
      end
    end)
    |> Arca.Data.project()
  end

  def update(%Prima.Actor{scope: :platform}, _user_id, _attrs), do: {:error, :not_found}
  def update(%Prima.Actor{}, _user_id, _attrs), do: {:error, :cross_tenant}

  @doc """
  Merge `patch` into the person's preferences document (`users.prefs`,
  JSON) as the row reads under the transaction's write lock, a key
  patched to `nil` removed, in one
  transaction: two writers of different keys each keep the other's,
  whichever commits first. `updated_at` is stamped here.
  """
  @spec merge_prefs(Prima.Actor.t(), String.t(), map()) ::
          {:ok, map()} | {:error, :not_found} | refusal() | write_refusal()
  def merge_prefs(%Prima.Actor{scope: :platform} = actor, user_id, patch)
      when is_binary(user_id) and user_id != "" and is_map(patch) do
    Arca.Repo.Errors.on_file(actor, "Arca.Users.merge_prefs", fn ->
      Arca.Repo.transaction(fn ->
        query = from(u in User, where: u.id == ^user_id)

        with {:ok, user} <- found(query |> Arca.Repo.one()),
             {:ok, user} <-
               user
               |> User.update_changeset(%{
                 prefs: Jason.encode!(merged_prefs(user.prefs, patch)),
                 updated_at: DateTime.utc_now()
               })
               |> Arca.Repo.update()
               |> settled() do
          user
        else
          {:error, reason} -> Arca.Repo.rollback(reason)
        end
      end)
    end)
    |> Arca.Data.project()
  end

  def merge_prefs(%Prima.Actor{scope: :platform}, _user_id, _patch), do: {:error, :not_found}
  def merge_prefs(%Prima.Actor{}, _user_id, _patch), do: {:error, :cross_tenant}

  # A stored document that does not read as an object is replaced, as
  # reading it answers no preferences.
  defp merged_prefs(stored, patch) do
    current =
      case is_binary(stored) && Jason.decode(stored) do
        {:ok, %{} = map} -> map
        _unreadable -> %{}
      end

    current |> Map.merge(patch) |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  Mint a person, as ONE transaction run only by the control plane's
  holder (`Arca.Repo.owned/3`): a server whose slot was taken mints no one
  (`{:error, :not_owner}`).

  `opts`:

    * `admission:` (required) — how the person is made here
      (`Arca.Schemas.User.admissions/0`), recorded on their row.
    * `setup:` — for the `setup` admission, the setup token's digest,
      spent in this transaction (`Arca.InstallationClaims.spend!/1`).
    * `verify:` — the higher owner's check (`ARCHITECTURE.md` §4.4), run
      inside the transaction after the installation guard and before any
      row is written. A zero-arity function answering `:ok` or
      `{:error, reason}`, which refuses the mint with that reason, so a
      refused mint has written nothing. It writes nothing and makes no
      network call.
    * `also:` — the higher owner's closure (`ARCHITECTURE.md` §4.4), run
      inside the transaction after the person's rows are written. It is
      handed the person as a plain map and answers `:ok` or
      `{:error, reason}`, which rolls the whole mint back with that reason.
      It writes only its owner's rows through Arca and makes no network
      call.
    * `namespace:` — the name the person takes as their namespace when no
      person here holds it, decided after the installation guard, so under
      the order every mint serializes on: of two admissions taking one
      name at once, the later is made without it, never refused. A writer
      outside that order (a namespace recorded at a sign-in) may still take
      the name before the insert: the insert that meets the name's unique
      index then makes the person without it.

  The installation guard runs first, inside the same transaction
  (`Arca.InstallationClaims.guard!/2`): the installation's first person is
  made only by `setup`; a `setup` mint spends its token and writes the
  platform administrator's mark (`users.platform_admin_at`) in this
  transaction, on the first person and on a later one alike; no other mint
  writes it. Every other admission onto an empty file is `:not_set_up`,
  and a `setup` whose token does not admit is `:setup_closed`.
  """
  @spec mint(Prima.Actor.t(), map(), keyword()) ::
          {:ok, map()}
          | {:error,
             :not_set_up
             | :setup_closed
             | :not_owner
             | term()}
          | refusal()
          | write_refusal()
  def mint(actor, user_attrs, opts)

  def mint(%Prima.Actor{scope: :platform} = actor, user_attrs, opts)
      when is_map(user_attrs) and is_list(opts) do
    admission = Keyword.fetch!(opts, :admission)

    if admission in User.admissions() do
      mint_guarded(actor, admission, user_attrs, opts)
    else
      {:error, {:invalid, %{admission: ["is not an admission"]}}}
    end
  end

  def mint(%Prima.Actor{}, _user_attrs, _opts), do: {:error, :cross_tenant}

  defp mint_guarded(actor, admission, user_attrs, opts) do
    verify = Keyword.get(opts, :verify, fn -> :ok end)
    also = Keyword.get(opts, :also, fn _user -> :ok end)
    user_attrs = user_attrs |> Map.new() |> Map.put(:admission, admission)

    Arca.Repo.owned(actor.instance, "Arca.Users.mint", fn ->
      case Arca.InstallationClaims.guard!(admission, opts[:setup]) do
        {:error, _reason} = refusal ->
          refusal

        admitted when admitted in [:first, :admin, :ok] ->
          with :ok <- also_ran(verify.()),
               {:ok, user} <-
                 person_row(admitted, free_namespace(user_attrs, opts[:namespace])),
               :ok <- also_ran(also.(Arca.Data.project(user))) do
            {:ok, {admitted, user}}
          end
      end
    end)
    |> case do
      {:ok, {:first, user}} ->
        # Committed: the installation holds its first person from here on.
        Arca.InstallationClaims.first_person_made()
        {:ok, user}

      {:ok, {_admitted, user}} ->
        {:ok, user}

      {:error, _reason} = refusal ->
        refusal
    end
  end

  # The namespace a mint takes, read under the mints' order (`mint/3`): a
  # name another person holds is left out.
  defp free_namespace(user_attrs, name) when is_binary(name) do
    if Arca.Repo.exists?(from(u in User, where: u.namespace == ^name)),
      do: user_attrs,
      else: Map.put(user_attrs, :namespace, name)
  end

  defp free_namespace(user_attrs, nil), do: user_attrs

  # The person's row. One that meets the namespace's unique index, a name
  # taken since it was read free, is written without it: the named insert
  # does nothing on that index alone (`namespace_taken/0`), which neither
  # raises nor aborts the mint's transaction, and answers
  # how many rows it wrote, so a row it did not write is written again
  # unnamed. An id already held, read under the mints' order, goes to the
  # plain insert, whose unique index answers the conflict it always was.
  defp person_row(admitted, %{namespace: name} = user_attrs) when is_binary(name) do
    changeset = admitted |> born() |> User.changeset(user_attrs)
    unnamed = Map.delete(user_attrs, :namespace)

    with {:ok, person} <- Ecto.Changeset.apply_action(changeset, :insert) do
      if Arca.Repo.exists?(from(u in User, where: u.id == ^person.id)) do
        person_row(admitted, unnamed)
      else
        fields = person |> Map.from_struct() |> Map.take(User.__schema__(:fields))

        case Arca.Repo.insert_all(User, [fields],
               on_conflict: :nothing,
               conflict_target: namespace_taken(),
               returning: true
             ) do
          {1, [user]} -> {:ok, user}
          {0, _none} -> person_row(admitted, unnamed)
        end
      end
    else
      {:error, changeset} -> {:error, refusal(changeset)}
    end
  end

  defp person_row(admitted, user_attrs), do: admitted |> insert(user_attrs) |> settled()

  defp insert(admitted, user_attrs),
    do: admitted |> born() |> User.changeset(user_attrs) |> Arca.Repo.insert()

  # The namespace's unique index, partial over the named rows
  # (`users_namespace_index` in the baseline), as a conflict target SQLite
  # matches to it.
  defp namespace_taken, do: {:unsafe_fragment, "(namespace) WHERE namespace IS NOT NULL"}

  # A person setup admits, the installation's first or a later one, is born
  # with the platform administrator's mark, on the row itself and past
  # every changeset.
  defp born(admitted) when admitted in [:first, :admin],
    do: %User{platform_admin_at: DateTime.utc_now()}

  defp born(:ok), do: %User{}

  defp also_ran(:ok), do: :ok
  defp also_ran({:error, _reason} = refusal), do: refusal

  defp also_ran(other) do
    raise ArgumentError,
          "a verify: or also: closure answers :ok or {:error, reason}, got " <>
            Prima.LoggerContext.shape(other)
  end

  # ---- internal --------------------------------------------------------------

  defp found(nil), do: {:error, :not_found}
  defp found(%User{} = user), do: {:ok, user}

  defp settled({:ok, %User{} = user}), do: {:ok, user}
  defp settled({:error, %Ecto.Changeset{} = changeset}), do: {:error, refusal(changeset)}

  defp refusal(%Ecto.Changeset{errors: errors} = changeset) do
    if unique?(errors), do: :conflict, else: Arca.Data.invalid(changeset)
  end

  defp unique?(errors) do
    Enum.any?(errors, fn {_field, {_message, meta}} -> meta[:constraint] == :unique end)
  end
end
