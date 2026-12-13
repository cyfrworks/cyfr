# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Session do
  @moduledoc """
  Session management for CYFR.

  Provides session storage backed by `Arca.SessionStorage`.
  Tokens are hashed (SHA-256) before storage —
  the actual token is never persisted.

  ## Usage

      # Create a session — only after the door admitted the person
      # (`Sanctum.SignIn`)
      {:ok, session} = Sanctum.Session.create(ctx, address: address, kid: kid, head: head)

      # Load context from session token
      {:ok, ctx} = Sanctum.Session.load(instance, session.token, :screen)

      # Refresh session (extend expiration)
      {:ok, session} = Sanctum.Session.refresh(instance, session.token)

      # Destroy session on logout
      {:ok, :removed} = Sanctum.Session.destroy(instance, session.token, :loopback)

  ## Session Format

  Each session contains:
  - `token` - Random 32-byte base64 token
  - `user_id` - The person's id on this server (`usr_…`, `Prima.PersonId`)
  - `email` - Email (optional)
  - `provider` - How the session was signed for (e.g., "passkey", "device")
  - `created_at` - ISO 8601 timestamp
  - `expires_at` - ISO 8601 timestamp (30 days by default; extended on activity)

  ## Storage

  Sessions are stored via `Arca.SessionStorage`.
  Tokens are stored as SHA-256 hashes for indexed lookups.
  Expired sessions are automatically cleaned up.
  """

  require Logger

  alias Sanctum.Context

  # The idle timeout is the `session_ttl_hours` platform setting (720, 30
  # days, by default), read through `Arca.PlatformSettings.effective/1` on
  # each create and refresh. Sessions slide forward on activity (see
  # `refresh_if_stale/2`), so it is an idle timeout, not a hard cap.
  @token_bytes 32
  # Year 9999 — used as expires_at when TTL is 0 (infinite)
  # Microsecond precision so it dumps cleanly into the `:utc_datetime_usec`
  # `expires_at` column.
  @never_expires ~U[9999-12-31 23:59:59.999999Z]

  # `{:ok, 0}` is sessions that never idle out, an intentional self-hosted
  # choice. The setting refuses a stale value: a store that cannot answer
  # it is `{:error, :unavailable}`, and nothing is issued or extended on a
  # window this member cannot read.
  defp session_ttl_hours(instance) do
    case Arca.PlatformSettings.effective(instance, "session_ttl_hours") do
      {:ok, hours} when is_integer(hours) and hours >= 0 ->
        {:ok, hours}

      {:ok, other} ->
        Logger.error(
          "[Sanctum.Session] the stored session_ttl_hours #{inspect(other)} is not a " <>
            "whole number of hours; refusing until it is"
        )

        {:error, :unavailable}

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, reason} when reason in [:uninstalled, :unknown_key] ->
        raise "[Sanctum.Session] session_ttl_hours cannot be read: the setting is #{reason}"
    end
  end

  defp expires_at(0, _now), do: @never_expires
  defp expires_at(hours, now), do: DateTime.add(now, hours * 3600, :second)

  @type session :: %{
          token: String.t(),
          user_id: String.t(),
          email: String.t() | nil,
          provider: String.t(),
          created_at: String.t(),
          expires_at: String.t()
        }

  # ============================================================================
  # Public API
  # ============================================================================

  @doc """
  Create a new session for an authenticated context. Callers are the
  sign-in paths (the module doc of `Sanctum`), after the door admitted
  the person and `Sanctum.Tenancy.resolve_status/2` bound the admitted
  context; nothing else mints one.

  The session is written in the issuance transaction
  (`Arca.SecurityTransitions.Issuance`): the person and the session's
  athanor are locked and reread, and must still be active at the
  generations the context read (`ctx.credential_binding`), and the
  athanor must still be the person's own. A context that read
  its standing before a denial or an archive therefore cannot mint a
  session after the allow or the reopen: `{:error, :stale_generation}`.
  A context with no binding is `{:error, :missing_generation}` — except
  where `generation_snapshot:` supplies one read from the rows
  (`Sanctum.Tenancy.generation_snapshot/3`), which only a test fixture
  building a context by hand does. `{:error, :unauthenticated}` is a
  person or athanor that no longer stands, and
  `{:error, :unavailable}` an idle timeout the store cannot answer.

  ## The key and the head

  A sign-in by a key of the person's account (`Sanctum.SignIn`) names that
  key (`kid:`) and the account head it was verified under (`head:`), both
  or neither. The store writes them on the session under the person's
  lock, where the head must still be the cached head of the person's
  account (`Arca.SessionStorage.create_session/3`, `{:error, :stale_head}`
  otherwise): a refresh that moved the head either committed first and
  refuses the session, or waits for it and then retires it with the key
  it removed. A session no key signed names neither.

  ## Where and when

  A session records the address of the entry that made it (`address:`,
  `Sanctum.address/2`), required: it is good at either entry of that
  address and at no other (`Sanctum.Caller.establish/3`), and a boot
  whose server no longer has the address retires it (`retire_elsewhere/1`).

  A browser's sign-in hands its user agent (`user_agent:`), and the
  session records the browser and system it names in words
  (`Sanctum.UserAgent`), never the user agent itself. A session is last
  seen at its sign-in, and then at most once a minute while it is used:
  a load that finds it seen over a minute ago says a sighting is due
  (`load_sliding/3`), and its caller records one (`seen/2`).

  Returns a session map containing the token and identity fields.
  """
  @spec create(Context.t(), keyword()) :: {:ok, session()} | {:error, term()}
  def create(%Context{} = ctx, opts \\ []) when is_list(opts) do
    with {:ok, binding} <- key_binding(opts),
         {:ok, address} <- address(ctx.instance, opts),
         {:ok, via} <- via(opts),
         {:ok, expectation} <- Sanctum.Issuance.expectation(ctx, opts) do
      token = generate_token()

      minting =
        Map.merge(binding, %{
          token_hash: hash_token(token),
          token_prefix: String.slice(token, 0, 8),
          address: address,
          via: via,
          client_id: Keyword.get(opts, :client_id)
        })
        |> Map.merge(where_from(Keyword.get(opts, :user_agent)))

      with {:ok, session} <- insert(ctx, expectation, minting),
           do: {:ok, Map.put(session, :token, token)}
    end
  end

  defp where_from(user_agent) do
    {browser, system} = Sanctum.UserAgent.words(user_agent)
    %{browser: browser, system: system}
  end

  # The address the session is made at: one the server has.
  defp address(instance, opts) do
    address = Keyword.get(opts, :address)

    if is_binary(address) and address in Sanctum.addresses(instance),
      do: {:ok, address},
      else: {:error, :invalid_request}
  end

  # The install row the sign-in came through on the tunnel entry, or nil
  # off it (`Sanctum.Link.via/3`): a tunnel peer that stands on no install
  # row makes no session.
  defp via(opts) do
    case Keyword.get(opts, :via) do
      via when is_binary(via) or is_nil(via) -> {:ok, via}
      _none -> {:error, :not_standing}
    end
  end

  # The key that signed for the session and the head it was verified
  # under, both or neither.
  defp key_binding(opts) do
    case {Keyword.get(opts, :kid), Keyword.get(opts, :head)} do
      {nil, nil} ->
        {:ok, %{kid: nil, head: nil}}

      {kid, head} when is_binary(kid) and is_binary(head) ->
        {:ok, %{kid: kid, head: head}}

      _one ->
        {:error, :invalid_request}
    end
  end

  @doc """
  Activate the session a protected device's unlock ticket was redeemed for
  (`Sanctum.DeviceUnlock.redeem/1`): the explicit entry from a device's
  standing to a person's session, never a relaxation of `create/2`.
  `held` is what the ticket held: the session id the unlock reserved as a
  row no token loads, the client, the person, athanor and email, the
  issuance expectation the device channel's context read and that
  context's credential deadline, its certificate's expiry. The row takes
  a new token, the provider `unlock`, and an expiry 60 seconds after the
  database's clock, never past the certificate: `session_ttl_hours` plays
  no part, so zero never lifts the bound. It is bound to the device's key
  (the expectation's `kid`) and the account head this CYFR holds now, under
  the issuance fence, so a walk that removes the key ends it. It is
  activated in the issuance
  transaction the expectation names, which locks and rereads the person,
  athanor, client and certificate, then the reserved row
  (`Arca.SessionStorage.activate_client_session/3`): a row a lock retired
  is `{:error, :reservation_retired}`. Answers `%{token, expires_at}`, or
  the refusals `create/2` answers.
  """
  @spec create_unlocked(Prima.Instance.t(), map()) ::
          {:ok, %{token: String.t(), expires_at: DateTime.t()}} | {:error, term()}
  def create_unlocked(
        instance,
        %{session_id: "ses_" <> _ = session_id, client_id: client_id, expectation: expectation} =
          held
      )
      when is_binary(client_id) do
    token = generate_token()

    with {:ok, now} <- db_now(),
         {:ok, head} <- account_head(instance, held.user_id) do
      expires_at =
        Enum.min(
          [DateTime.add(now, Sanctum.DeviceUnlock.lifetime_ms(), :millisecond), held.deadline],
          DateTime
        )

      attrs = %{
        id: session_id,
        client_id: client_id,
        user_id: held.user_id,
        token_prefix: String.slice(token, 0, 8),
        kid: Map.get(expectation, :kid),
        head: head,
        expires_at: expires_at
      }

      case Arca.SessionStorage.activate_client_session(instance, hash_token(token), attrs,
             lock: Sanctum.Issuance.lock(expectation),
             verify: Sanctum.Issuance.verify(expectation)
           ) do
        :ok ->
          broadcast_session_created(instance, %{})
          {:ok, %{token: token, expires_at: expires_at}}

        {:error, _reason} = refusal ->
          refusal
      end
    end
  end

  # The account head this CYFR holds for the person now: the head an
  # unlocked session names, which the fence holds to the cached head.
  defp account_head(instance, user_id) do
    case Arca.PersonIdentities.get(Prima.Actor.system(instance), user_id) do
      {:ok, %{head_hash: head}} when is_binary(head) -> {:ok, head}
      {:ok, _none} -> {:error, :unauthenticated}
      {:error, :not_found} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp db_now do
    {:ok, Arca.ServerMetaStorage.now!()}
  rescue
    _unanswered -> {:error, :unavailable}
  end

  # What a session is minted under: its token's hash and first
  # characters, and the step run after the insert in its transaction.
  defp insert(%Context{} = ctx, expectation, minting) do
    with {:ok, hours} <- session_ttl_hours(ctx.instance) do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      insert(ctx, expectation, now, expires_at(hours, now), minting)
    end
  end

  defp insert(%Context{} = ctx, expectation, now, expires_at, minting) do
    # A session carries no permission list: it is a person's, and what
    # they may do is decided by their own athanor, its consents
    # and the policy on every request — never by a bag frozen at sign-in.
    attrs = %{
      token_prefix: minting.token_prefix,
      user_id: ctx.user_id,
      email: ctx.email,
      provider: ctx.provider,
      address: minting.address,
      # A resolved context carries its athanor; a nil marks a not-yet-resolved
      # session (user with no athanor) and is re-resolved on load. No
      # scope is persisted: every session works inside its athanor, and the
      # platform-admin capability is re-read from the person's row on load.
      athanor_id: ctx.athanor_id,
      # The key that signed for the session and the head it was verified
      # under, fenced by the store under the person's lock.
      kid: minting.kid,
      head: minting.head,
      client_id: minting.client_id,
      via: minting.via,
      browser: minting.browser,
      system: minting.system,
      expires_at: expires_at,
      inserted_at: now
    }

    case Arca.SessionStorage.create_session(ctx.instance, minting.token_hash, attrs,
           lock: Sanctum.Issuance.lock(expectation),
           verify: Sanctum.Issuance.verify(expectation)
         ) do
      :ok ->
        session = %{
          user_id: ctx.user_id,
          email: ctx.email,
          provider: ctx.provider,
          created_at: DateTime.to_iso8601(now),
          expires_at: DateTime.to_iso8601(expires_at)
        }

        broadcast_session_created(ctx.instance, session)
        {:ok, session}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Load a Context from a session token, for a request that came in by the
  door `via` (`Prima.Via`), which the context carries. A missing or
  unknown door raises before the store is read, so no refusal of the
  token hides it.

  Returns a Context with the persistent identity fields populated and
  ephemeral fields (request_id, etc.) nil. Returns `{:error, :invalid_session}`
  if the token is unknown or expired.

  The context is the console's interactive class (`auth_method: :session`),
  the one a person's session carries on every surface.

  ## Examples

      {:ok, ctx} = Sanctum.Session.load(instance, "abc123...", :screen)
      ctx.user_id
      #=> "123"

  """
  @spec load(Prima.Instance.t(), String.t(), Prima.Via.t()) ::
          {:ok, Context.t()}
          | {:error, :invalid_session | :database_error | :namespace_unavailable}
  def load(instance, token, via) when is_binary(token),
    do: load_by_hash(instance, hash_token(token), Context.via!(via))

  @doc """
  `load/3`, also saying what upkeep the session is due, read off the row
  the load already read, so the caller starts a write only when one
  would land: `:slide`, its sliding refresh (about a day, or half the
  TTL, since it was last extended), and `:seen`, a sighting (last seen
  over a minute ago, `seen/2`).
  """
  @spec load_sliding(Prima.Instance.t(), String.t(), Prima.Via.t()) ::
          {:ok, Context.t(), [:slide | :seen]}
          | {:error, :invalid_session | :database_error | :namespace_unavailable}
  def load_sliding(instance, token, via) when is_binary(token) do
    via = Context.via!(via)
    token_hash = hash_token(token)

    with {:ok, row} <- stored(instance, token_hash),
         {:ok, ctx} <- row_to_context(instance, row, token_hash, via) do
      due =
        [
          slide: row.slides and slide_due?(instance, row.expires_at),
          seen: seen_due?(row.last_seen_at)
        ]
        |> Enum.filter(&elem(&1, 1))
        |> Enum.map(&elem(&1, 0))

      {:ok, ctx, due}
    end
  end

  @doc """
  Record that the session `token` was used now, unless it was already
  seen within the last minute: one write a minute at most, whichever
  member serves it. A store that cannot answer costs the sighting alone.
  """
  @spec seen(Prima.Instance.t(), String.t()) :: :ok
  def seen(instance, token) when is_binary(token) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    _written = Arca.SessionStorage.seen(instance, hash_token(token), now, seen_since(now))
    :ok
  end

  @seen_every_seconds 60

  defp seen_due?(nil), do: true

  defp seen_due?(%DateTime{} = last_seen_at),
    do: DateTime.compare(last_seen_at, seen_since(DateTime.utc_now())) == :lt

  defp seen_since(now), do: DateTime.add(now, -@seen_every_seconds, :second)

  @doc """
  Load a Context from a session's row key (`token_hash/1`) rather than its
  token: what `Sanctum.Caller.revalidate_session/1` rebuilds a retained
  context from, since a holder keeps the hash and never the token. The
  same assembly as `load/3`, with the same results.
  """
  @spec load_by_hash(Prima.Instance.t(), binary(), Prima.Via.t()) ::
          {:ok, Context.t()}
          | {:error, :invalid_session | :database_error | :namespace_unavailable}
  def load_by_hash(instance, token_hash, via) when is_binary(token_hash) do
    via = Context.via!(via)

    with {:ok, row} <- stored(instance, token_hash),
         do: row_to_context(instance, row, token_hash, via)
  end

  # A session that names a client stands on it too, read again at every
  # load: the client still active. Its revocation, its certificate's and
  # every other retirement end the session's row in their own transition
  # (`Arca.DeviceCertificates`, `Arca.PairedClients`); a load reads that
  # row and recomputes no retirement. Whether the session slides with use
  # (`slides`) follows the client's verified source, never what it reports
  # of its holder: a passkey sign-in's slides as any session does, and a
  # protected device's only on its channel.
  defp stored(instance, token_hash) do
    case Arca.SessionStorage.get_session(instance, token_hash) do
      {:ok, %{client_id: nil} = row} -> {:ok, Map.put(row, :slides, true)}
      {:ok, row} -> client_stands(instance, row)
      {:error, :not_found} -> {:error, :invalid_session}
      # A store that cannot answer, and a file whose opening is not open
      # here (an ended activation's caller): neither says the session ended.
      {:error, _unanswered} -> {:error, :database_error}
    end
  end

  defp client_stands(instance, %{client_id: client_id, user_id: user_id} = row) do
    case Arca.PairedClients.list(Prima.Actor.system(instance),
           user_id: user_id,
           standing: :active
         ) do
      {:ok, clients} ->
        case Enum.find(clients, &(&1.id == client_id)) do
          %{source_kind: source} -> {:ok, Map.put(row, :slides, source == "passkey")}
          nil -> {:error, :invalid_session}
        end

      {:error, _unanswered} ->
        {:error, :database_error}
    end
  end

  defp client_stands(_instance, _row), do: {:error, :invalid_session}

  @doc """
  When the session whose row key is `token_hash` (`token_hash/1`, a
  context's `session_token_hash`) ends unless activity extends it: its
  row's `expires_at`. `{:error, :invalid_session}` when no living session
  has that key, `{:error, :database_error}` when the store cannot say.
  """
  @spec expires_at_by_hash(Prima.Instance.t(), binary()) ::
          {:ok, DateTime.t()} | {:error, :invalid_session | :database_error}
  def expires_at_by_hash(instance, token_hash) when is_binary(token_hash) do
    case Arca.SessionStorage.get_session(instance, token_hash) do
      {:ok, row} -> {:ok, row.expires_at}
      {:error, :not_found} -> {:error, :invalid_session}
      {:error, :database_error} -> {:error, :database_error}
    end
  end

  @doc """
  Refresh a session, extending its expiration time.

  ## Examples

      {:ok, session} = Sanctum.Session.refresh(instance, "abc123...")
      # Expires `session_ttl_hours` (30 days by default) from the refresh

  """
  @spec refresh(Prima.Instance.t(), String.t()) ::
          {:ok, session()} | {:error, :invalid_session | :database_error | :unavailable}
  def refresh(instance, token) when is_binary(token) do
    token_hash = hash_token(token)

    with {:ok, _row} <- get_session_direct(instance, token),
         {:ok, hours} <- session_ttl_hours(instance) do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      case Arca.SessionStorage.refresh_session(instance, token_hash, expires_at(hours, now)) do
        :ok ->
          case get_session_direct(instance, token) do
            {:ok, row} -> {:ok, row_to_external(row, token)}
            {:error, :not_found} -> {:error, :invalid_session}
            {:error, :database_error} -> {:error, :database_error}
          end

        {:error, :not_found} ->
          {:error, :invalid_session}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, :not_found} -> {:error, :invalid_session}
      {:error, :database_error} -> {:error, :database_error}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  @doc """
  Extend a session's expiration, but only if it hasn't been extended recently.
  Never a protected device's session, which only its device channel moves
  (`Sanctum.DeviceUnlock.slide/2`); `refresh/2` does not find one either.
  A passkey sign-in's slides as any session does: its client is the
  passkey's, decided by the client's source.

  This is the activity-based ("sliding window") refresh used on the hot path —
  calling `refresh/2` on every authenticated request would write the session
  row each time, so this no-ops unless more than ~1 day (or half the TTL,
  whichever is smaller) has elapsed since the last extension. Always returns `:ok`
  (best-effort — load/write failures are swallowed). No-op for infinite (TTL 0)
  sessions.
  """
  @spec refresh_if_stale(Prima.Instance.t(), String.t()) :: :ok
  def refresh_if_stale(instance, token) when is_binary(token) do
    with {:ok, %{slides: true} = row} <- stored(instance, hash_token(token)),
         true <- slide_due?(instance, row.expires_at),
         {:ok, _session} <- refresh(instance, token) do
      :ok
    else
      _ -> :ok
    end
  end

  # Whether a session expiring at `expires_at` is due its sliding refresh:
  # more than ~1 day (or half the TTL, whichever is smaller) has passed
  # since it was last extended. Never for infinite (TTL 0) sessions, nor
  # while the idle timeout cannot be read.
  defp slide_due?(instance, %DateTime{} = expires_at) do
    case session_ttl_hours(instance) do
      {:ok, 0} ->
        false

      {:error, :unavailable} ->
        false

      {:ok, ttl_hours} ->
        ttl_seconds = ttl_hours * 3600
        stale_after = ttl_seconds - min(86_400, div(ttl_seconds, 2))
        DateTime.diff(expires_at, DateTime.utc_now()) < stale_after
    end
  end

  @doc """
  Drop the established-context memo for every session the user holds,
  without revoking any of them.

  For mutations that narrow what a LIVE session may reach — an athanor
  archived, not a door action: the next request re-derives
  through `Sanctum.Tenancy.revalidate/1` instead of serving the cached
  athanor for the memo TTL. The door's revocations go through
  `revoke_all_for_user/2`, which drops the memo as a side effect of
  deleting the rows.
  """
  @spec invalidate_memo_for_user(Prima.Instance.t(), String.t()) :: :ok
  def invalidate_memo_for_user(instance, user_id) when is_binary(user_id) do
    instance
    |> Arca.SessionStorage.hashes_by_user(user_id)
    |> Enum.each(&Sanctum.Caller.invalidate_hash(instance, &1))
  end

  @doc """
  Revoke every session of a person (server-denied, or removed as an
  operator). Announces the revocation as a denial
  (`Sanctum.Telemetry.sessions_revoked/4`), so mounted LiveViews let go
  and tell their person why.
  """
  @spec revoke_all_for_user(Prima.Instance.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def revoke_all_for_user(instance, user_id) when is_binary(user_id) do
    # The delete answers the hashes of exactly the rows it removed, which
    # are what is announced and whose memos go: the revocation is
    # announced before the memos (`announce_revoked/4`).
    with {:ok, %{hashes: hashes, live: live}} <-
           Arca.SessionStorage.delete_by_user(instance, user_id) do
      broadcast_sessions_revoked(instance, user_id, :denied, hashes)
      Enum.each(hashes, &Sanctum.Caller.invalidate_hash(instance, &1))
      {:ok, live}
    end
  end

  @doc """
  Announce sessions a committed transaction already removed: drop the
  established-context memo of each token hash that transaction's DELETE
  returned, then announce the revocation for `reason`
  (`Cyfr.Bus.Session.reasons/0`) as `revoke_all_for_user/2` does. Called
  only after the commit, so a context re-established in between finds no
  row to cache.
  """
  @spec announce_revoked(
          Prima.Instance.t(),
          String.t(),
          [binary()],
          :denied | :device_removed | :signed_out
        ) :: :ok
  def announce_revoked(instance, user_id, hashes, reason)
      when is_binary(user_id) and is_list(hashes) do
    # The revocation, which says why, goes before each memo's drop, which
    # makes a holder of that session revalidate too: a page whose session
    # went hears the reason first, so it can tell its person. The rows are
    # gone already, so a holder that revalidates on either is refused.
    broadcast_sessions_revoked(instance, user_id, reason, hashes)
    Enum.each(hashes, &Sanctum.Caller.invalidate_hash(instance, &1))
    :ok
  end

  @doc """
  Destroy a session (logout) at the `entry` the request came in by: a
  session made at the other address stands, and the answer is
  `{:ok, :absent}`, as it is with no entry.

  ## Examples

      {:ok, :removed} = Sanctum.Session.destroy(instance, "abc123...", :loopback)

  Answers as `destroy_by_hash/3` does.
  """
  @spec destroy(Prima.Instance.t(), String.t(), Sanctum.entry() | nil) ::
          {:ok, :removed | :absent} | {:error, term()}
  def destroy(instance, token, entry) when is_binary(token) do
    case Sanctum.address(instance, entry) do
      nil -> {:ok, :absent}
      address -> destroy_by_hash(instance, hash_token(token), address)
    end
  end

  @doc """
  Clean up expired sessions.

  Returns `{:ok, count}`, the number of rows removed, or
  `{:error, :database_error}` when the store cannot answer.
  """
  @spec cleanup(Prima.Instance.t()) :: {:ok, non_neg_integer()} | {:error, :database_error}
  def cleanup(instance) do
    Arca.SessionStorage.cleanup_expired_sessions(instance)
  end

  @doc """
  End every session made at an address the server no longer has
  (`Sanctum.addresses/1`), and every device certificate issued for one
  (`Sanctum.DeviceCerts.audience/1`), with the sessions that stand on it:
  the boot's step before the endpoint serves, so adding, changing or
  removing the browser address signs out only what was signed in there.
  Each ended session's memo is dropped here and announced to the rest of
  the server (`Sanctum.Caller.invalidate_hash/2`). Answers how many of each
  it ended, or `{:error, :unavailable}` when the store cannot answer.
  """
  @spec retire_elsewhere(Prima.Instance.t()) ::
          {:ok, %{sessions: non_neg_integer(), certificates: non_neg_integer()}}
          | {:error, :unavailable}
  def retire_elsewhere(instance) do
    addresses = Sanctum.addresses(instance)

    homes =
      for address <- addresses,
          {:ok, home} <- [Prima.Identity.Encoding.canonical_home(address)],
          do: home

    with {:ok, hashes} <- Arca.SessionStorage.delete_elsewhere(instance, addresses),
         {:ok, %{certificate_ids: ids, session_hashes: standing}} <-
           Arca.DeviceCertificates.revoke_elsewhere(instance, homes) do
      ended = Enum.uniq(hashes ++ standing)
      Enum.each(ended, &Sanctum.Caller.invalidate_hash(instance, &1))
      {:ok, %{sessions: length(ended), certificates: length(ids)}}
    else
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # ============================================================================
  # Internal
  # ============================================================================

  defp get_session_direct(instance, token) do
    Arca.SessionStorage.get_session(instance, hash_token(token))
  end

  defp generate_token do
    @token_bytes
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  @doc """
  The row key for a session token: its SHA-256.

  Handed to a context so a caller can retire its own session without the
  token travelling any further than the plug that read it.
  """
  @spec token_hash(String.t()) :: binary()
  def token_hash(token) when is_binary(token), do: hash_token(token)

  @doc """
  End the session `id` of the context's own person, and nothing else: the
  person signs one session of theirs here out, whichever browser or
  device holds it, their own included (`session.end`). The row goes, then
  its memo, and the revocation is announced, so a page or stream under it
  lets go (`announce_revoked/4`). Another person's session, a protected
  device's reservation or an unknown id is `{:error, :not_found}`; no
  person is `{:error, :unauthenticated}`.
  """
  @spec end_own(Context.t(), String.t()) ::
          :ok | {:error, :not_found | :unauthenticated | :unavailable}
  def end_own(
        %Context{plane: plane, authenticated: true, user_id: user_id, instance: instance},
        id
      )
      when plane != :guest and is_binary(user_id) and is_binary(id) do
    if Prima.PersonId.person?(user_id) do
      case Arca.SessionStorage.delete_own(instance, user_id, id) do
        {:ok, hash} -> announce_revoked(instance, user_id, [hash], :signed_out)
        {:error, :not_found} -> {:error, :not_found}
        {:error, :database_error} -> {:error, :unavailable}
      end
    else
      {:error, :unauthenticated}
    end
  end

  def end_own(%Context{}, _id), do: {:error, :unauthenticated}

  @doc """
  Destroy a session addressed by its row key rather than its token, at
  the address it was made at: `{:ok, :removed}` when this call removed its
  row, `{:ok, :absent}` when there was none there
  (`Arca.SessionStorage.delete_session/2`), and on either the
  established-context memo of that key dropped. An error leaves the
  session as it was.
  """
  @spec destroy_by_hash(Prima.Instance.t(), binary(), String.t()) ::
          {:ok, :removed | :absent} | {:error, term()}
  def destroy_by_hash(instance, hash, address) when is_binary(hash) and is_binary(address) do
    with {:ok, _gone} = gone <- Arca.SessionStorage.delete_session(instance, hash, address) do
      # After the row delete, so an establish racing the logout cannot
      # re-cache a context the delete is about to orphan.
      Sanctum.Caller.invalidate_hash(instance, hash)
      gone
    end
  end

  defp hash_token(token), do: :crypto.hash(:sha256, token)

  # One return shape — {:ok, ctx} | {:error, :namespace_unavailable} — so
  # the caller stops discriminating structurally on struct-vs-tuple.
  #
  # The one assembly of a session's context: the row key
  # (`session_token_hash`) and the binding that names it are stamped here
  # together and nowhere else.
  defp row_to_context(instance, row, token_hash, via) do
    # A namespace is a publishing credential, not identity: a person
    # without one is as signed in as anyone, with `namespace: nil`.
    case namespace_of(instance, row.user_id) do
      {:ok, ns} ->
        ctx =
          Context.build(
            instance: instance,
            user_id: row.user_id,
            email: row.email,
            provider: row.provider,
            namespace: ns,
            # A person holds every declared permission; the gates that
            # matter are their own athanor, consent and policy, applied on
            # every request.
            permissions: Context.person_permissions(),
            # The persisted athanor is a STARTING POINT, never trusted on its
            # own: revalidate/1 re-checks it against the person's own athanor.
            # A nil means the session was never resolved (no athanor at create
            # time); revalidation reads it again and the tenant gate still
            # bounces a genuinely athanor-less user.
            athanor_id: row.athanor_id,
            scope: :athanor,
            auth_method: :session,
            session_token_hash: token_hash,
            session_address: row.address,
            session_via: row.via,
            # A protected device's session ends at its row's expiry unless
            # the device's channel slides it: a holder of this context, a
            # mounted page or an open stream, is bounded by it.
            credential_deadline: if(row.slides, do: nil, else: row.expires_at),
            via: via,
            authenticated: true
          )

        # Re-validated against the person's CURRENT standing, so a denial,
        # a cleared mark or an archived athanor takes effect at once;
        # a store that cannot say is a 503, never yesterday's answer.
        with {:ok, revalidated} <- revalidated(ctx) do
          bound(revalidated, token_hash)
        end

      {:error, _reason} ->
        # The users row could not be read — distinct from "no namespace".
        # Surface a retryable error so the caller returns 503 rather than
        # signing a valid person in as someone with no publisher namespace.
        {:error, :namespace_unavailable}
    end
  end

  defp revalidated(ctx) do
    case Sanctum.Tenancy.revalidate(ctx) do
      {:ok, revalidated} -> {:ok, revalidated}
      {:error, :unavailable} -> {:error, :database_error}
    end
  end

  # The generations this context read, from a second read of the rows
  # after revalidation chose the athanor: a read that raced a transition
  # names the older generation, and the locked check at issuance refuses
  # it. A person with no row, and a context the door no longer admits,
  # carry no binding and can issue nothing.
  defp bound(%Context{authenticated: false} = ctx, _token_hash), do: {:ok, ctx}

  defp bound(%Context{} = ctx, token_hash) do
    with {:ok, snapshot} <- snapshot_of(ctx) do
      binding =
        snapshot &&
          %{
            source_kind: :session,
            source_id: Base.url_encode64(token_hash, padding: false),
            user_generation: snapshot.user_generation,
            athanor_generation: snapshot.athanor_generation
          }

      {:ok, %{ctx | credential_binding: binding}}
    end
  end

  defp snapshot_of(%Context{} = ctx) do
    case Sanctum.Tenancy.generation_snapshot(ctx.instance, ctx.user_id, ctx.athanor_id) do
      {:ok, snapshot} -> {:ok, snapshot}
      {:error, :not_found} -> {:ok, nil}
      {:error, :unavailable} -> {:error, :database_error}
    end
  end

  defp namespace_of(instance, user_id) do
    case Sanctum.Namespace.lookup_status(instance, user_id) do
      {:ok, ns} -> {:ok, ns}
      :not_claimed -> {:ok, nil}
      {:error, _} = err -> err
    end
  end

  defp row_to_external(row, token) do
    %{
      token: token,
      user_id: row.user_id,
      email: row.email,
      provider: row.provider,
      created_at: Prima.Time.iso8601(row.inserted_at),
      expires_at: Prima.Time.iso8601(row.expires_at)
    }
  end

  # Subscribers hear that a session was created. No token travels: a
  # subscriber holds only the session of its own request. Sanctum
  # announces; the host's bridge is what broadcasts.
  defp broadcast_session_created(instance, _session),
    do: Sanctum.Telemetry.session_created(instance)

  defp broadcast_sessions_revoked(instance, user_id, reason, hashes),
    do: Sanctum.Telemetry.sessions_revoked(instance, user_id, reason, hashes)
end
