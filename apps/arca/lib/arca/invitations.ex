# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.Invitations do
  @moduledoc """
  Invitations to become a person here (`Arca.Schemas.Invitation`): each
  stored by the hash of its code (`code_hash`, the lowercase hex SHA-256
  of the code's 32 bytes) and never the code, with the person who issued
  it, the shared thread it seats its newcomer in or none, the name it
  offers its newcomer or none, and its expiry.
  Who may issue, revoke or redeem one is `Sanctum.Invitations`'.

  An invitation is bound to its issuer's standing when it was issued:
  `issuer_generation` is their `security_generation` as their row stood
  when it was written, read in the insert's transaction under a shared
  lock on that row and never taken from an argument. A transition that
  raises it and committed first is read there; one that starts later
  waits for the invitation, then raises it past the recorded value.

  ## The first argument

  Every function matches `scope: :platform` and refuses an athanor-scoped
  actor with `{:error, :cross_tenant}`: an invitation is to this CYFR and
  names at most a shared thread, which no athanor holds; it is found by
  its code before anyone is signed in, listed by its issuer, and redeemed
  by the admission of a person who holds no athanor yet, so none of them
  can be filtered by one athanor.

  ## Ends

  An invitation ends once. `revoke/2` sets `revoked_at` on an open row,
  one neither redeemed nor revoked, the close of the shared thread it
  names sets it with the close (`closed!/1`), and a declared restore sets
  it on every open row (`revoke_all!/0`). `redeem/3` marks a row redeemed by the
  person only while it is unredeemed, unrevoked and unexpired on the
  database's clock. Each is one conditional write whose row count is its
  answer, so of two redemptions racing for one code one marks it and the
  other finds it redeemed, and the baseline holds the two ends apart
  (`invitations_one_end`).

  A row crosses as a plain map (`Arca.Data`). A refusal is `:not_found`,
  `:redeemed`, `:conflict` (the code's hash is taken),
  `{:invalid, %{field => [message]}}` (an issuer naming no person here
  among them), `:cross_tenant`, `:not_owner` or `:database_error`.
  """

  import Ecto.Query

  alias Arca.Schemas.{Invitation, User}
  alias Arca.SharedThreadMembers

  @typedoc "An invitation row, as a plain map."
  @type row :: map()

  @doc """
  Write an invitation: `attrs` names its `:code_hash`, the person it is
  `:issued_by`, its `:lifetime_ms`, from which its expiry is set on the
  database's clock, and optionally the shared thread (`:thread_id`) it
  seats its newcomer in and the `:name` of the one person it is for. The
  issuer's generation is read from their row (the module doc). A thread
  the issuer no longer sits in, a closed one among them, is `:not_found`:
  the read and the write are one transaction, so a link is either refused
  here or cancelled by the close (`closed!/1`).

  An invitation widens who reaches this CYFR, so it is written only by
  the server holding the control plane's slot (`Arca.Repo.owned/3`).
  """
  @spec insert(Prima.Actor.t(), map()) ::
          {:ok, row()}
          | {:error,
             :conflict
             | {:invalid, map()}
             | :not_found
             | :cross_tenant
             | :not_owner
             | :database_error
             | :instance_closed}
  # arca:unscoped-ok an invitation is to this CYFR; it names at most a shared thread.
  def insert(%Prima.Actor{scope: :platform} = actor, attrs) when is_map(attrs) do
    with {:ok, fields} <- fields(Map.new(attrs)) do
      Arca.Repo.owned(actor.instance, "Arca.Invitations.insert", fn ->
        with {:ok, generation} <- issuer_generation(fields.issued_by),
             :ok <- issuer_seated(Map.get(fields, :thread_id), fields.issued_by) do
          now = Arca.ServerMetaStorage.now!()

          row = %{
            id: Prima.UUID7.generate_id("inv"),
            code_hash: fields.code_hash,
            issued_by: fields.issued_by,
            issuer_generation: generation,
            thread_id: Map.get(fields, :thread_id),
            name: Map.get(fields, :name),
            expires_at: DateTime.add(now, fields.lifetime_ms, :millisecond),
            inserted_at: now,
            updated_at: now
          }

          case Arca.Repo.insert_all(Invitation, [row], on_conflict: :nothing) do
            {1, _} -> {:ok, Arca.Repo.get!(Invitation, row.id)}
            {0, _} -> {:error, :conflict}
          end
        end
      end)
    end
  end

  def insert(%Prima.Actor{}, _attrs), do: {:error, :cross_tenant}

  @doc "The invitation `id` names."
  @spec get(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an invitation is read by its id for its issuer or the
  # platform administrator, whom `Sanctum.Invitations` decides.
  def get(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.get", fn ->
      found(Arca.Repo.get(Invitation, id))
    end)
    |> Arca.Data.project()
  end

  def get(%Prima.Actor{}, _id), do: {:error, :cross_tenant}

  @doc """
  The invitation whose code hashes to `code_hash`, read before anyone is
  signed in: what the invitation page shows, and what redemption decides
  on.
  """
  @spec by_code_hash(Prima.Actor.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok the pre-authentication read of an invitation by the
  # hash of its bearer code: no actor or athanor exists yet, and the hash is
  # the only key.
  def by_code_hash(%Prima.Actor{scope: :platform} = actor, code_hash) when is_binary(code_hash) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.by_code_hash", fn ->
      found(Arca.Repo.get_by(Invitation, code_hash: code_hash))
    end)
    |> Arca.Data.project()
  end

  def by_code_hash(%Prima.Actor{}, _code_hash), do: {:error, :cross_tenant}

  @doc """
  The open invitations, at most `limit`, those that expire last first,
  after the one `cursor` names (`{expires_at, id}`, from the page before)
  or from the first: unredeemed, unrevoked and unexpired on the database's
  clock. What a tunnel peer's reach reads, page by page, for whether this
  CYFR is open to joining (`Sanctum.Link`).
  """
  @spec open(Prima.Actor.t(), pos_integer(), {DateTime.t(), String.t()} | nil) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  def open(actor, limit, cursor \\ nil)

  # arca:unscoped-ok the pre-authentication read of whether any invitation
  # is open: a peer's reach is decided before any person or athanor is known.
  def open(%Prima.Actor{scope: :platform} = actor, limit, cursor)
      when is_integer(limit) and limit > 0 do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.open", fn ->
      now = Arca.ServerMetaStorage.now!()

      query =
        from(i in Invitation,
          where: is_nil(i.redeemed_at) and is_nil(i.revoked_at) and i.expires_at > ^now,
          order_by: [desc: i.expires_at, desc: i.id],
          limit: ^limit
        )

      query =
        case cursor do
          {at, id} ->
            where(query, [i], i.expires_at < ^at or (i.expires_at == ^at and i.id < ^id))

          nil ->
            query
        end

      {:ok, Arca.Repo.all(query)}
    end)
    |> Arca.Data.project()
  end

  def open(%Prima.Actor{}, _limit, _cursor), do: {:error, :cross_tenant}

  @doc """
  Revoke every open invitation that still holds a `tunnel_key`, one bound
  to an app's request before invitations were one link: an opening's step,
  before it admits anyone, so none of them admits through its link again.
  Answers the ids revoked, sorted. It only narrows who gets in, so it
  needs no slot of the control plane.
  """
  @spec revoke_bound(Prima.Actor.t()) ::
          {:ok, [String.t()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an opening revokes every open invitation of the server
  # that an app's request bound.
  def revoke_bound(%Prima.Actor{scope: :platform} = actor) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.revoke_bound", fn ->
      now = Arca.ServerMetaStorage.now!()

      {_count, ids} =
        Arca.Repo.update_all(
          from(i in Invitation,
            where: not is_nil(i.tunnel_key) and is_nil(i.redeemed_at) and is_nil(i.revoked_at),
            select: i.id
          ),
          set: [revoked_at: now, updated_at: now]
        )

      {:ok, Enum.sort(ids || [])}
    end)
  end

  def revoke_bound(%Prima.Actor{}), do: {:error, :cross_tenant}

  @doc """
  Revoke every open invitation for the @name `name`: a block of that name
  takes the way in it offered. Answers each revoked one's id and the
  thread it names (`nil` for none), sorted. It only
  narrows who gets in, so it needs no slot of the control plane.
  """
  @spec revoke_named(Prima.Actor.t(), String.t()) ::
          {:ok, [{String.t(), String.t() | nil}]}
          | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok a block revokes every open invitation of the server
  # for the one @name it names, whoever issued it.
  def revoke_named(%Prima.Actor{scope: :platform} = actor, name) when is_binary(name) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.revoke_named", fn ->
      now = Arca.ServerMetaStorage.now!()

      {_count, revoked} =
        Arca.Repo.update_all(
          from(i in Invitation,
            where: i.name == ^name and is_nil(i.redeemed_at) and is_nil(i.revoked_at),
            select: {i.id, i.thread_id}
          ),
          set: [revoked_at: now, updated_at: now]
        )

      {:ok, Enum.sort(revoked || [])}
    end)
  end

  def revoke_named(%Prima.Actor{}, _name), do: {:error, :cross_tenant}

  @doc false
  # Revoke every open invitation into the thread `thread_id`, inside the
  # transaction that closes it, under the thread's lock.
  @spec closed!(String.t()) :: :ok
  # arca:unscoped-ok a close's invitations: those of the one thread the caller locked.
  # arca:db-raise-ok a step inside the caller's transaction.
  def closed!(thread_id) when is_binary(thread_id) do
    Arca.Repo.Errors.bound!()
    now = Arca.ServerMetaStorage.now!()

    Arca.Repo.update_all(
      from(i in Invitation,
        where: i.thread_id == ^thread_id and is_nil(i.redeemed_at) and is_nil(i.revoked_at)
      ),
      set: [revoked_at: now, updated_at: now]
    )

    :ok
  end

  @doc """
  Every invitation, newest first, or with `issued_by:` the ones that
  person issued, and with `pending: true` only those still to be used:
  neither used nor revoked, and unexpired on the database's clock.
  """
  @spec list(Prima.Actor.t(), keyword()) ::
          {:ok, [row()]} | {:error, :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an issuer's invitations are listed by their issuer,
  # and the platform administrator lists them all.
  def list(%Prima.Actor{scope: :platform} = actor, opts) when is_list(opts) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.list", fn ->
      query = from(i in Invitation, order_by: [desc: i.inserted_at, desc: i.id])

      query =
        case Keyword.get(opts, :issued_by) do
          nil -> query
          issued_by when is_binary(issued_by) -> where(query, [i], i.issued_by == ^issued_by)
        end

      query =
        if Keyword.get(opts, :pending) == true do
          now = Arca.ServerMetaStorage.now!()

          where(
            query,
            [i],
            is_nil(i.redeemed_at) and is_nil(i.revoked_at) and i.expires_at > ^now
          )
        else
          query
        end

      {:ok, Arca.Repo.all(query)}
    end)
    |> Arca.Data.project()
  end

  def list(%Prima.Actor{}, _opts), do: {:error, :cross_tenant}

  @doc """
  Revoke the invitation `id`: `revoked_at` is set only on an open row.
  One revoked already answers as it stands; one redeemed is `:redeemed`.
  """
  @spec revoke(Prima.Actor.t(), String.t()) ::
          {:ok, row()}
          | {:error, :not_found | :redeemed | :cross_tenant | :database_error | :instance_closed}
  # arca:unscoped-ok an invitation is revoked by its id for its issuer or
  # the platform administrator, whom `Sanctum.Invitations` decides.
  def revoke(%Prima.Actor{scope: :platform} = actor, id) when is_binary(id) do
    Arca.Repo.Errors.on_file(actor, "Arca.Invitations.revoke", fn ->
      now = Arca.ServerMetaStorage.now!()

      Arca.Repo.update_all(
        from(i in Invitation,
          where: i.id == ^id and is_nil(i.redeemed_at) and is_nil(i.revoked_at)
        ),
        set: [revoked_at: now, updated_at: now]
      )

      case Arca.Repo.get(Invitation, id) do
        nil -> {:error, :not_found}
        %Invitation{redeemed_at: %DateTime{}} -> {:error, :redeemed}
        %Invitation{} = invitation -> {:ok, invitation}
      end
    end)
    |> Arca.Data.project()
  end

  def revoke(%Prima.Actor{}, _id), do: {:error, :cross_tenant}

  @doc """
  Redeem the invitation whose code hashes to `code_hash` for the person
  `user_id`, in the caller's transaction (the admission's mint): one
  conditional write, which marks the row only while it is unredeemed,
  unrevoked and unexpired on the database's clock. Answers the row it
  marked, or `:not_found` when it marked none.
  """
  @spec redeem(Prima.Actor.t(), String.t(), String.t()) ::
          {:ok, row()} | {:error, :not_found | :cross_tenant}
  # arca:unscoped-ok redeemed by the admission of a person who holds no
  # athanor yet, by the hash of the bearer code they present.
  # arca:db-raise-ok a step inside the admission's transaction, whose mint
  # rescues around it.
  def redeem(%Prima.Actor{scope: :platform} = actor, code_hash, user_id)
      when is_binary(code_hash) and is_binary(user_id) do
    Arca.Repo.Errors.bound!(actor)

    now = Arca.ServerMetaStorage.now!()

    marked =
      from(i in Invitation,
        where:
          i.code_hash == ^code_hash and is_nil(i.redeemed_at) and is_nil(i.revoked_at) and
            i.expires_at > ^now,
        select: i.id
      )

    case Arca.Repo.update_all(marked,
           set: [redeemed_by: user_id, redeemed_at: now, updated_at: now]
         ) do
      {1, [id]} -> {:ok, Arca.Data.project(Arca.Repo.get!(Invitation, id))}
      {0, _} -> {:error, :not_found}
    end
  end

  def redeem(%Prima.Actor{}, _code_hash, _user_id), do: {:error, :cross_tenant}

  @doc """
  `redeem/3` for a person who already exists, in one transaction of its
  own under this server's slot (`Arca.Repo.owned/3`, `:not_owner` once
  a successor holds it): the conditional write, then `opts[:also]`, the higher
  owner's closure (`ARCHITECTURE.md` §4.4), handed the redeemed row. It
  answers `:ok` or `{:error, reason}`, which rolls the redemption back
  with that reason, leaving the invitation open. `:not_found` when the
  write marked no row.
  """
  @spec redeem_for(Prima.Actor.t(), String.t(), String.t(), keyword()) ::
          {:ok, row()}
          | {:error, :not_found | :not_owner | :cross_tenant | :database_error | term()}
  def redeem_for(%Prima.Actor{scope: :platform} = actor, code_hash, user_id, opts)
      when is_binary(code_hash) and is_binary(user_id) and is_list(opts) do
    also = Keyword.fetch!(Keyword.validate!(opts, [:also]), :also)

    Arca.Repo.owned(actor.instance, "Arca.Invitations.redeem_for", fn ->
      with {:ok, row} <- redeem(actor, code_hash, user_id),
           :ok <- also.(row),
           do: {:ok, row}
    end)
  end

  def redeem_for(%Prima.Actor{}, _code_hash, _user_id, _opts), do: {:error, :cross_tenant}

  @doc false
  @spec revoke_all!() :: [String.t()]
  # A declared restore's revocation, in its transaction
  # (`Arca.SecurityTransitions.restore/2`): every open invitation, expired
  # or not, is revoked, so no invitation issued before the backup was taken
  # admits a person after it. Answers the ids revoked, sorted.
  # arca:unscoped-ok a declared restore revokes every open invitation of the server.
  # arca:db-raise-ok a transaction step: its caller rescues around the transaction.
  def revoke_all! do
    Arca.Repo.Errors.bound!()

    now = Arca.ServerMetaStorage.now!()

    {_count, ids} =
      Arca.Repo.update_all(
        from(i in Invitation,
          where: is_nil(i.redeemed_at) and is_nil(i.revoked_at),
          select: i.id
        ),
        set: [revoked_at: now, updated_at: now]
      )

    Enum.sort(ids || [])
  end

  # ---- internals -------------------------------------------------------------

  # The issuer's generation as their row stands, under a shared lock on it
  # (the module doc). A person is locked before their invitations, as
  # every standing transition takes them (`Arca.SecurityTransitions`).
  defp issuer_generation(user_id) do
    from(u in User, where: u.id == ^user_id, select: u.security_generation)
    |> Arca.Repo.one()
    |> case do
      generation when is_integer(generation) -> {:ok, generation}
      nil -> {:error, {:invalid, %{issued_by: ["names no person here"]}}}
    end
  end

  # A link into a thread stands on its issuer's seat there, which goes as
  # they leave and with every close.
  defp issuer_seated(nil, _user_id), do: :ok

  defp issuer_seated(thread_id, user_id),
    do: if(SharedThreadMembers.seated?(thread_id, user_id), do: :ok, else: {:error, :not_found})

  defp fields(attrs) do
    lifetime = attrs[:lifetime_ms]

    errors =
      [
        {:code_hash, is_binary(attrs[:code_hash]) and attrs[:code_hash] =~ ~r/\A[0-9a-f]{64}\z/},
        {:issued_by, Prima.PersonId.person?(attrs[:issued_by])},
        {:lifetime_ms, is_integer(lifetime) and lifetime > 0},
        {:thread_id, thread?(attrs[:thread_id])},
        {:name, is_nil(attrs[:name]) or (is_binary(attrs[:name]) and attrs[:name] != "")}
      ]
      |> Enum.reject(&elem(&1, 1))
      |> Map.new(fn {field, _ok} -> {field, ["is required or malformed"]} end)

    if errors == %{},
      do: {:ok, Map.take(attrs, [:code_hash, :issued_by, :lifetime_ms, :thread_id, :name])},
      else: {:error, {:invalid, errors}}
  end

  defp thread?(nil), do: true
  defp thread?(id), do: is_binary(id) and String.starts_with?(id, "sth_")

  defp found(nil), do: {:error, :not_found}
  defp found(%Invitation{} = invitation), do: {:ok, invitation}
end
