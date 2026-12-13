# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Arca.SessionStorage do
  @moduledoc """
  Storage operations for sessions.

  This module provides the database layer for session storage.
  It's called by `Sanctum.Session` which handles token hashing.

  Tokens are stored as SHA-256 hashes for indexed lookups.
  Session metadata (user_id, email, provider) is stored as plaintext, and
  every session records the address of the entry that made it (`address`),
  which an opening that no longer has it deletes it by (`delete_elsewhere/2`).

  A session an account's key signed for records that key's `kid` and the
  account head it was verified under (`head`), both or neither: the
  insert refuses a head that is not the cached head of the person's
  account (`Arca.DirectoryHeads.fence!/2`, read under the person's lock,
  so an advance that retires the key either retires this session or
  refuses it). The cached head's walk ends every session bound to a key
  it removes, and a recovery every session of the person, bound to a key
  or not (`delete_bound!/2`).

  A protected device's unlock reserves a session row that records its
  paired `client_id` and that no token loads (`reserve_client_session/3`),
  and the ticket's redemption activates it under its token
  (`activate_client_session/4`). Its `expires_at` is the device channel's:
  `slide_client_sessions/5` moves it, never past the certificate's expiry
  and never for a session already expired, and `refresh_session/3`, the
  browser's sliding refresh, never moves it. A lock deletes exactly the
  session it names, reserved or active (`delete_client_sessions/3`); a
  revocation of the client, or of a certificate of the client that was
  still unexpired, deletes all of its sessions (`delete_clients!/1`).
  """

  import Ecto.Query

  alias Arca.Schemas.Session

  # A protected device's session: reserved at its unlock, which no token
  # loads, and active once its ticket is redeemed.
  @reserved "unlock_reserved"
  @unlocked "unlock"

  # ============================================================================
  # Sessions
  # ============================================================================

  @doc """
  Insert a new session, in the issuance transaction
  (`Arca.SecurityTransitions.Issuance`): `lock:` names the rows the
  session's standing rests on and `verify:` is the caller's policy over
  them, asked with them locked. A standing transition that retires the
  person or the athanor either commits first and is reread here, or waits
  for this session and then retires it.

  `attrs.address` is the address of the entry that made the session, as
  a reservation's is (`reserve_client_session/3`).
  `attrs[:kid]` and `attrs[:head]` name the key that signed for the
  session and the account head it was verified under, both or neither
  (`{:error, {:invalid, _}}`); a head that is not the cached head of the
  person's account is `{:error, :stale_head}`. A protected device's session
  is never created here: its unlock reserves it and its redemption
  activates it (`activate_client_session/4`). A passkey sign-in's names
  `attrs[:client_id]`, the passkey's client
  (`Arca.PairedClients.record_passkey/2`), which must be that person's,
  active and a passkey's, read locked in the transaction
  (`{:error, :client_not_active}`), so a revocation that committed first
  mints nothing and one that follows ends the session with the client.

  Answers `:ok`, or the policy's refusal with nothing written, or
  `{:error, :not_owner}` from a server that no longer owns its slot.
  """
  @spec create_session(Prima.Instance.t(), binary(), map(), keyword()) :: :ok | {:error, term()}
  def create_session(%Prima.Instance{} = instance, token_hash, attrs, opts)
      when is_binary(token_hash) and is_list(opts) do
    lock = Keyword.fetch!(opts, :lock)
    verify = Keyword.fetch!(opts, :verify)

    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.create_session", fn ->
      Arca.SecurityTransitions.Issuance.run(instance, lock, verify, fn _locked ->
        with :ok <- passkey_client_stands(attrs),
             :ok <- install_stands(attrs),
             :ok <- insert_session(token_hash, attrs) do
          {:ok, :inserted}
        end
      end)
      |> case do
        {:ok, :inserted} -> :ok
        {:error, _reason} = refusal -> refusal
      end
    end)
  end

  defp insert_session(token_hash, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    row = %{
      id: Prima.UUID7.generate_id("ses"),
      token_hash: token_hash,
      token_prefix: attrs[:token_prefix],
      user_id: attrs.user_id,
      email: attrs[:email],
      provider: attrs.provider,
      address: attrs.address,
      # A nil athanor is a real state: the session exists from sign-in on,
      # before the caller's athanor is resolved. The athanor is resolved
      # again on the next load; nothing is coerced.
      athanor_id: attrs[:athanor_id],
      kid: attrs[:kid],
      head: attrs[:head],
      client_id: attrs[:client_id],
      via: attrs[:via],
      browser: attrs[:browser],
      system: attrs[:system],
      expires_at: attrs.expires_at,
      inserted_at: Map.get(attrs, :inserted_at, now),
      last_seen_at: Map.get(attrs, :inserted_at, now)
    }

    with :ok <- bound(attrs.user_id, attrs) do
      Arca.Repo.insert_all(Session, [row])
      :ok
    end
  end

  # The key and head a session binds, fenced under the person's lock; a
  # session no key signed takes the person's lock alone, the order every
  # issuance keeps.
  defp bound(user_id, attrs) do
    case {attrs[:kid], attrs[:head]} do
      {nil, nil} ->
        _locked = Arca.DirectoryHeads.lock_person!(user_id)
        :ok

      {kid, head} ->
        if Prima.Identity.Encoding.digest?(kid) and Prima.Identity.Encoding.digest?(head) do
          with {:ok, _identifier} <- Arca.DirectoryHeads.fence!(user_id, head), do: :ok
        else
          {:error, {:invalid, %{kid: ["names the key and the head it was verified under"]}}}
        end
    end
  end

  # arca:unscoped-ok one person's passkey client, named by the session it is about to stand under.
  defp passkey_client_stands(%{client_id: client_id, user_id: user_id})
       when is_binary(client_id) do
    from(p in Arca.Schemas.PairedClient,
      where:
        p.id == ^client_id and p.user_id == ^user_id and p.source_kind == "passkey" and
          p.standing == "active",
      select: p.id
    )
    |> Arca.Repo.one()
    |> case do
      nil -> {:error, :client_not_active}
      _id -> :ok
    end
  end

  defp passkey_client_stands(_attrs), do: :ok

  # A session made through an installation stands on its install row
  # (`Arca.PairedClients.install_stands/1`).
  defp install_stands(attrs), do: Arca.PairedClients.install_stands(Map.get(attrs, :via))

  @doc """
  Get a session by token_hash. Returns `{:ok, row}` or `{:error, :not_found}`.

  Only returns non-expired sessions.
  """
  @spec get_session(Prima.Instance.t(), binary()) ::
          {:ok, map()} | {:error, :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok sessions are credential-keyed; athanor_id is nullable pre-resolution (tenancy fabric).
  def get_session(%Prima.Instance{} = instance, token_hash) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.get_session", fn ->
      now = DateTime.utc_now()

      # Select a struct with everything except the secret token_hash/token_prefix.
      query =
        from(s in Session,
          where: s.token_hash == ^token_hash and s.expires_at > ^now,
          limit: 1,
          select: [
            :id,
            :user_id,
            :email,
            :provider,
            :address,
            :athanor_id,
            :kid,
            :head,
            :client_id,
            :via,
            :expires_at,
            :inserted_at,
            :last_seen_at
          ]
        )

      case Arca.Repo.one(query) do
        nil -> {:error, :not_found}
        row -> {:ok, row}
      end
    end)
    |> Arca.Data.project()
  end

  @doc """
  Record that the session `token_hash` was used at `now`, unless it was
  already seen after `since`: one write a minute at most however many
  requests it serves. Answers `:ok` whether it wrote or not.
  """
  @spec seen(Prima.Instance.t(), binary(), DateTime.t(), DateTime.t()) ::
          :ok | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok sessions are addressed by token hash: the credential is the scope.
  def seen(%Prima.Instance{} = instance, token_hash, %DateTime{} = now, %DateTime{} = since)
      when is_binary(token_hash) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.seen", fn ->
      from(s in Session,
        where: s.token_hash == ^token_hash and (is_nil(s.last_seen_at) or s.last_seen_at < ^since)
      )
      |> Arca.Repo.update_all(set: [last_seen_at: now])

      :ok
    end)
  end

  @doc """
  The person `user_id`'s sessions that stand, newest first: each its `id`,
  the `kid` that signed for it, its `browser` and `system`, when it was
  signed in (`inserted_at`) and last seen, and its `token_hash`, which
  names the caller's own session and never leaves Sanctum. A protected
  device's reservation, which no token loads yet, is none.
  """
  @spec list_live(Prima.Instance.t(), String.t()) ::
          {:ok, [map()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok sessions are person-owned rows; the person is the scope.
  def list_live(%Prima.Instance{} = instance, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.list_live", fn ->
      now = DateTime.utc_now()

      rows =
        from(s in Session,
          where: s.user_id == ^user_id and s.expires_at > ^now and s.provider != ^@reserved,
          order_by: [desc: s.inserted_at, desc: s.id],
          select: %{
            id: s.id,
            kid: s.kid,
            browser: s.browser,
            system: s.system,
            inserted_at: s.inserted_at,
            last_seen_at: s.last_seen_at,
            token_hash: s.token_hash
          }
        )
        |> Arca.Repo.all()

      {:ok, rows}
    end)
  end

  @doc """
  End the session `id` of the person `user_id`, and nothing else: another
  person's session, a reservation or an id this store does not hold is
  `{:error, :not_found}`. Answers the ended session's token hash, for the
  caller to retire after this returns.
  """
  @spec delete_own(Prima.Instance.t(), String.t(), String.t()) ::
          {:ok, binary()} | {:error, :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok sessions are person-owned rows; the person and the id are the scope.
  def delete_own(%Prima.Instance{} = instance, user_id, id)
      when is_binary(user_id) and is_binary(id) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.delete_own", fn ->
      from(s in Session,
        where: s.id == ^id and s.user_id == ^user_id and s.provider != ^@reserved,
        select: s.token_hash
      )
      |> Arca.Repo.delete_all()
      |> case do
        {1, [hash]} -> {:ok, hash}
        {0, _} -> {:error, :not_found}
      end
    end)
  end

  @doc """
  Update a session's expires_at. A protected device's session is not
  found here: only its device channel moves it (`slide_client_sessions/5`).
  A passkey sign-in's, whose client is the passkey's, slides as any
  session does.
  """
  @spec refresh_session(Prima.Instance.t(), binary(), DateTime.t()) ::
          :ok | {:error, :not_found | :database_error | :instance_closed}
  # arca:unscoped-ok sessions are addressed by token hash — the credential is
  # the scope, and the athanor is a column on the row it finds.
  def refresh_session(%Prima.Instance{} = instance, token_hash, new_expires_at) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.refresh_session", fn ->
      passkeys =
        from(p in Arca.Schemas.PairedClient, where: p.source_kind == "passkey", select: p.id)

      query =
        from(s in Session,
          where:
            s.token_hash == ^token_hash and
              (is_nil(s.client_id) or s.client_id in subquery(passkeys))
        )

      case Arca.Repo.update_all(query, set: [expires_at: new_expires_at]) do
        {0, _} -> {:error, :not_found}
        {_, _} -> :ok
      end
    end)
  end

  @doc """
  Reserve the session `id` of the protected device `attrs.client_id` when
  its unlock challenge names it: a row of the person (`attrs.user_id`,
  `:email`, `:athanor_id`) that no token loads, since its token hash has no
  token behind it, expiring at `attrs.expires_at`, the challenge's
  deadline, which the proof carries to the ticket's
  (`hold_client_reservation/4`). A lock retires it
  (`delete_client_sessions/3`), before the proof or after, and the
  ticket's redemption activates it (`activate_client_session/4`); whether
  a lock happened is this row's absence, never a cache entry's. Written under
  the server's slot (`Arca.Repo.owned/3`). With `attrs.via`, the install
  row the unlock came through, the session is good through that
  installation alone, and is reserved only while that row stands
  (`:client_not_active` otherwise), under its lock, as a session made
  through it is.
  """
  @spec reserve_client_session(Prima.Instance.t(), String.t(), map()) ::
          :ok | {:error, :client_not_active | :not_owner | :database_error | :instance_closed}
  def reserve_client_session(
        %Prima.Instance{} = instance,
        "ses_" <> _ = id,
        %{client_id: client_id} = attrs
      )
      when is_binary(client_id) do
    Arca.Repo.owned(instance, "Arca.SessionStorage.reserve_client_session", fn ->
      with :ok <- install_stands(attrs), do: reserved(id, client_id, attrs)
    end)
    |> case do
      {:ok, :reserved} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp reserved(id, client_id, attrs) do
    row = %{
      id: id,
      token_hash: :crypto.strong_rand_bytes(32),
      user_id: attrs.user_id,
      email: attrs[:email],
      provider: @reserved,
      address: attrs.address,
      via: attrs[:via],
      athanor_id: attrs[:athanor_id],
      client_id: client_id,
      expires_at: usec(attrs.expires_at),
      inserted_at: Arca.ServerMetaStorage.now!()
    }

    {1, _} = Arca.Repo.insert_all(Session, [row])
    {:ok, :reserved}
  end

  @doc """
  Carry the reservation `id` of the protected device `client_id` to
  `until`, its ticket's deadline, under the server's slot, while it is
  still reserved and unexpired on the database's clock; one a lock or the
  channel's end deleted, or that expired, is
  `{:error, :reservation_retired}`.
  """
  @spec hold_client_reservation(Prima.Instance.t(), String.t(), String.t(), DateTime.t()) ::
          :ok
          | {:error, :reservation_retired | :not_owner | :database_error | :instance_closed}
  # arca:unscoped-ok a reserved session is addressed by its own id and the client its unlock reserved it for.
  def hold_client_reservation(%Prima.Instance{} = instance, client_id, id, %DateTime{} = until)
      when is_binary(client_id) and is_binary(id) do
    Arca.Repo.owned(instance, "Arca.SessionStorage.hold_client_reservation", fn ->
      now = Arca.ServerMetaStorage.now!()

      from(s in Session,
        where:
          s.id == ^id and s.client_id == ^client_id and s.provider == ^@reserved and
            s.expires_at > ^now
      )
      |> Arca.Repo.update_all(set: [expires_at: usec(until)])
      |> case do
        {1, _} -> {:ok, :held}
        {0, _} -> {:error, :reservation_retired}
      end
    end)
    |> case do
      {:ok, :held} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Activate the reserved session `attrs.id` of the protected device
  `attrs.client_id` under the token whose hash is `token_hash`, in the
  issuance transaction (`create_session/4`'s `lock:` and `verify:`): after
  the person, athanor, client and certificates are locked and
  reread, the reserved row is locked and, while it is still reserved and
  unexpired on the database's clock, takes the token, the provider
  `unlock`, `attrs.expires_at` and `attrs.kid` and `attrs.head` (bound as
  `create_session/4` binds them). A row a lock retired, the channel's end
  deleted or that expired is `{:error, :reservation_retired}`, with
  nothing written. The client's lock is taken before the row's, as a lock
  takes it, so a lock that committed first is read here and one that
  starts later waits and then retires the session.
  """
  @spec activate_client_session(Prima.Instance.t(), binary(), map(), keyword()) ::
          :ok | {:error, term()}
  # arca:unscoped-ok a reserved session is addressed by its own id and the client its unlock reserved it for.
  def activate_client_session(
        %Prima.Instance{} = instance,
        token_hash,
        %{id: id, client_id: client_id} = attrs,
        opts
      )
      when is_binary(token_hash) and is_binary(id) and is_binary(client_id) and is_list(opts) do
    lock = Keyword.fetch!(opts, :lock)
    verify = Keyword.fetch!(opts, :verify)

    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.activate_client_session", fn ->
      Arca.SecurityTransitions.Issuance.run(instance, lock, verify, fn _locked ->
        now = Arca.ServerMetaStorage.now!()

        reserved =
          from(s in Session,
            where:
              s.id == ^id and s.client_id == ^client_id and s.provider == ^@reserved and
                s.expires_at > ^now,
            select: s.id
          )
          |> Arca.Repo.one()

        with id when is_binary(id) <- reserved || {:error, :reservation_retired},
             :ok <- bound(attrs.user_id, attrs) do
          {1, _} =
            Arca.Repo.update_all(from(s in Session, where: s.id == ^id),
              set: [
                token_hash: token_hash,
                token_prefix: attrs[:token_prefix],
                provider: @unlocked,
                kid: attrs[:kid],
                head: attrs[:head],
                expires_at: usec(attrs.expires_at),
                inserted_at: now,
                last_seen_at: now
              ]
            )

          {:ok, :activated}
        end
      end)
      |> case do
        {:ok, :activated} -> :ok
        {:error, _reason} = refusal -> refusal
      end
    end)
  end

  @doc """
  Slide the active sessions `ids` of the protected device `client_id` to
  `lifetime_ms` past the database's clock, capped at `cap`, the expiry of
  the certificate the device's channel stands under, under the server's
  slot (`Arca.Repo.owned/3`): a server that lost it moves nothing. A
  session already expired stays expired, a reservation keeps the ticket's
  deadline, and one of another client is not moved. Answers the ids of
  `ids` that still stand, active or reserved.
  """
  @spec slide_client_sessions(
          Prima.Instance.t(),
          String.t(),
          [String.t()],
          pos_integer(),
          DateTime.t()
        ) :: {:ok, [String.t()]} | {:error, :not_owner | :database_error | :instance_closed}
  # arca:unscoped-ok sessions are addressed by the client their unlock created them for, and their own ids.
  def slide_client_sessions(
        %Prima.Instance{} = instance,
        client_id,
        ids,
        lifetime_ms,
        %DateTime{} = cap
      )
      when is_binary(client_id) and is_list(ids) and is_integer(lifetime_ms) do
    Arca.Repo.owned(instance, "Arca.SessionStorage.slide_client_sessions", fn ->
      now = Arca.ServerMetaStorage.now!()
      until = usec(Enum.min([DateTime.add(now, lifetime_ms, :millisecond), cap], DateTime))

      standing =
        from(s in Session,
          where: s.client_id == ^client_id and s.id in ^ids and s.expires_at > ^now
        )

      Arca.Repo.update_all(from(s in standing, where: s.provider == ^@unlocked),
        set: [expires_at: until]
      )

      {:ok, standing |> select([s], s.id) |> Arca.Repo.all() |> Enum.sort()}
    end)
  end

  @doc """
  Delete the sessions `ids` of the protected device `client_id`, whatever
  their expiry: a lock, or the end of the device's channel. The paired
  client's row is locked first, the lock a session's issuance under that
  client takes (`Arca.SecurityTransitions.Issuance`), so an issuance that
  committed first is deleted here and one that starts later reads what
  its caller marked before this ran. A session already gone, or one of
  another client, is left as it is. Answers the token hashes it deleted.
  """
  @spec delete_client_sessions(Prima.Instance.t(), String.t(), [String.t()]) ::
          {:ok, [binary()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok a lock names its client and the sessions it retires.
  def delete_client_sessions(%Prima.Instance{} = instance, client_id, ids)
      when is_binary(client_id) and is_list(ids) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.delete_client_sessions", fn ->
      fn ->
        _client =
          from(p in Arca.Schemas.PairedClient, where: p.id == ^client_id, select: p.id)
          |> Arca.Repo.one()

        {_count, hashes} =
          Arca.Repo.delete_all(
            from(s in Session,
              where: s.client_id == ^client_id and s.id in ^ids,
              select: s.token_hash
            )
          )

        hashes || []
      end
      |> Arca.Repo.locking_transaction()
      |> case do
        {:ok, hashes} -> {:ok, hashes}
        {:error, _reason} -> {:error, :database_error}
      end
    end)
  end

  @doc false
  @spec delete_clients!([String.t()]) :: [binary()]
  # Delete every session the protected devices `client_ids` created, in
  # the caller's transaction: their revocation (`Arca.PairedClients`).
  # Answers the deleted rows' token hashes.
  def delete_clients!([]), do: []

  # arca:unscoped-ok sessions addressed by the clients the caller revokes.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def delete_clients!(client_ids) when is_list(client_ids) do
    Arca.Repo.Errors.bound!()

    {_count, hashes} =
      Arca.Repo.delete_all(
        from(s in Session, where: s.client_id in ^client_ids, select: s.token_hash)
      )

    hashes || []
  end

  @doc false
  @spec delete_via!(String.t()) :: [binary()]
  # Delete every session made through the install row `via`, in the
  # caller's transaction, answering their token hashes for the caller to
  # drop from every memo once it commits.
  # arca:unscoped-ok sessions addressed by the install row the caller removes.
  # arca:db-raise-ok a transaction step: its callers rescue around it.
  def delete_via!(via) when is_binary(via) do
    Arca.Repo.Errors.bound!()

    {_count, hashes} =
      Arca.Repo.delete_all(from(s in Session, where: s.via == ^via, select: s.token_hash))

    hashes || []
  end

  @doc """
  Delete the session of token_hash made at `address`. Answers
  `{:ok, :removed}` when this delete removed its row and `{:ok, :absent}`
  when there was none to remove: either way no session row of that hash
  stands at that address once it answers, and one made at another address
  stands as it was. A store that cannot answer is
  `{:error, :database_error}`, and an opening not open here
  `{:error, :instance_closed}`; either says nothing about the row.
  """
  @spec delete_session(Prima.Instance.t(), binary(), String.t()) ::
          {:ok, :removed | :absent} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok signing out is addressed by the token being retired.
  def delete_session(%Prima.Instance{} = instance, token_hash, address) when is_binary(address) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.delete_session", fn ->
      query = from(s in Session, where: s.token_hash == ^token_hash and s.address == ^address)

      case Arca.Repo.delete_all(query) do
        {0, _} -> {:ok, :absent}
        {_removed, _} -> {:ok, :removed}
      end
    end)
  end

  @doc """
  Delete every session of one user. Answers `hashes`, the token hashes of
  the rows this delete removed, from the delete itself, so a caller names
  exactly the sessions it ended: not one swept before it, and every one
  inserted before it ran; and `live`, how many of them had not expired,
  read by the same statement: an expired session signed nobody in, so its
  removal signs nobody out.
  """
  @spec delete_by_user(Prima.Instance.t(), String.t()) ::
          {:ok, %{hashes: [binary()], live: non_neg_integer()}}
          | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok crossing athanors is the point: a person denied at the
  # door loses every session, wherever it was established.
  def delete_by_user(%Prima.Instance{} = instance, user_id) when is_binary(user_id) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.delete_by_user", fn ->
      now = DateTime.utc_now()

      {_count, rows} =
        Arca.Repo.delete_all(
          from(s in Session,
            where: s.user_id == ^user_id,
            select: {s.token_hash, s.expires_at > ^now}
          )
        )

      {:ok, %{hashes: Enum.map(rows, &elem(&1, 0)), live: Enum.count(rows, &live?/1)}}
    end)
  end

  # A comparison selected from SQLite answers 1 or 0.
  defp live?({_hash, live}), do: live in [true, 1]

  @doc """
  The token hashes of every session of one user — what a user-wide
  revocation invalidates in the established-context memo, which is keyed
  by hash. A store failure, or an opening not open here, returns `[]`:
  the delete that follows still lands, and the memo entries it misses
  lapse with the TTL.
  """
  @spec hashes_by_user(Prima.Instance.t(), String.t()) :: [binary()]
  def hashes_by_user(%Prima.Instance{} = instance, user_id) when is_binary(user_id) do
    # Deliberate fail-open to []: the revocation's delete still runs, and a
    # memo entry this read missed dies with the memo TTL — never a grant.
    # arca:unscoped-ok sessions are user-owned rows (a session exists from
    # sign-in on, before any athanor is resolved); user_id is the scope.
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.hashes_by_user", [], fn ->
      Arca.Repo.all(from(s in Session, where: s.user_id == ^user_id, select: s.token_hash))
    end)
  end

  @doc false
  # End every session of the people `user_ids` bound to the key `kid`, or
  # with `:all` every session of theirs, bound to a key or not: a refresh
  # read the key's removal, and a session
  # that key signed for must not outlive it; or a recovery or a gone
  # account, which replaces every way the person stood. Answers the token
  # hashes it ended, for the caller to invalidate after commit. Run in the
  # caller's transaction (`Arca.DirectoryHeads.advance/5`, `gone/2`).
  @spec delete_bound!([String.t()], String.t() | :all) :: [binary()]
  def delete_bound!([], _kid), do: []

  # arca:unscoped-ok sessions are person-owned; the people and the key are the scope.
  # arca:db-raise-ok a transaction step: its callers rescue around the transaction.
  def delete_bound!(user_ids, kid) when is_list(user_ids) do
    Arca.Repo.Errors.bound!()

    query =
      case kid do
        :all ->
          from(s in Session, where: s.user_id in ^user_ids)

        kid when is_binary(kid) ->
          from(s in Session, where: s.user_id in ^user_ids and s.kid == ^kid)
      end

    {_count, hashes} = Arca.Repo.delete_all(select(query, [s], s.token_hash))
    hashes || []
  end

  @doc """
  Delete all expired sessions of `instance`'s file. Used by daemon
  processes for housekeeping.

  Returns `{:ok, count}`, `{:error, :database_error}` when the store
  cannot answer, or `{:error, :instance_closed}`.
  """
  @spec cleanup_expired_sessions(Prima.Instance.t()) ::
          {:ok, non_neg_integer()} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok expiry is server-wide housekeeping over a column that
  # has nothing to do with tenancy.
  def cleanup_expired_sessions(%Prima.Instance{} = instance) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.cleanup_expired_sessions", fn ->
      now = DateTime.utc_now()
      query = from(s in Session, where: s.expires_at <= ^now)

      {count, _} = Arca.Repo.delete_all(query)
      {:ok, count}
    end)
  end

  @doc """
  Delete every session made at an address that is not one of
  `addresses`, the addresses the CYFR has now: an opening after its browser
  address was added, changed or removed signs out only what was signed
  in at an address it no longer has. Answers the deleted sessions' token
  hashes, for the caller to drop from its memo, or `{:error,
  :database_error}`.
  """
  @spec delete_elsewhere(Prima.Instance.t(), [String.t(), ...]) ::
          {:ok, [binary()]} | {:error, :database_error | :instance_closed}
  # arca:unscoped-ok the server's own addresses are the scope: a session
  # at an address the server no longer has is no one's to keep.
  def delete_elsewhere(%Prima.Instance{} = instance, [_ | _] = addresses) do
    Arca.Repo.Errors.on_file(instance, "Arca.SessionStorage.delete_elsewhere", fn ->
      query = from(s in Session, where: s.address not in ^addresses, select: s.token_hash)
      {_count, hashes} = Arca.Repo.delete_all(query)
      {:ok, hashes || []}
    end)
  end

  # An instant at the column's microsecond precision, as a certificate's
  # millisecond expiry arrives.
  defp usec(%DateTime{microsecond: {us, _precision}} = at), do: %{at | microsecond: {us, 6}}
end
