# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Caller do
  @moduledoc """
  One verb that establishes who is calling and where they work.

  A credential names a caller; what a surface needs is the finished
  Context — the principal named, its standing checked, the tenant gate
  passed, optionally focused on an athanor. This is the only builder of
  an authenticated Context: every surface hands its credential here and
  gets a Context or a named refusal its adapter maps to a halt, a
  redirect, or a status code.

  Credentials, and the standing each is held to:

    * `{:session, token}` — a person's session (the bare token is the
      same credential). The person's own athanor is resolved, the users row
      supplies the namespace, and a person the door no longer admits is
      `{:denied, ctx}`.
    * `{:api_key, raw}` — an athanor's key (`client_ip:` for its
      allowlist). The athanor is the key row's; the key stands while the athanor is open and
      its creator is not denied.
    * `{:frame_credential, bearer}` — the per-open credential of one
      frame the shell created (`Sanctum.TinctureAuth.verify_frame_credential/3`,
      `client_ip:` for a key's allowlist). Its row and its source's rows
      are read at every establish, never from the memo, so each use is
      within the session-freshness bound; a suspended, revoked or expired
      row, or a retired source, refuses it, and a remote person's session
      source pauses it as the session is paused (`:identity_stale`,
      `derived_standing/3`). The context acts as the person
      in the row's athanor, bound to the frame (`Sanctum.Context`'s
      `frame`: the tincture version and its digest,
      the frame id, the row's id and its mode, `:live` or `:validation`
      for a candidate version's trial), carrying the row's thread as its
      `frame_thread` (`:unbound` for a row of no thread) and the frame's
      tincture version as its `frame_ref`, with the frame's deadline as its
      credential deadline and no interactive class. A holder that keeps it
      establishes the bearer again rather than revalidating the context;
      `held: true` establishes it for a stream it already opened, whose
      credential deadline is then the row's (`held:` of
      `Sanctum.TinctureAuth.verify_frame_credential/3`).
    * `{:webhook, webhook}` — a verified webhook row (`request_id:`).
      Stands while its athanor is open and its creator is not denied.

  A paired device is established by `establish_device/3`, not
  `establish/3`: its one caller is `Sanctum.DeviceCerts`, which verified
  the device's proof of possession and certificate on its channel and
  read the rows the context is built from. The branch trusts that caller
  and reads nothing from the store.
  Host's export roster (`Cyfr.Boundaries`) does not name it, so no
  surface can hand it rows of its own.

  Every Context this module establishes from a credential carries
  `validated_at`, the instant its credential and standing were read from
  the store. A memo hit returns that same instant, so reuse never extends
  it. A context established from one already loaded (`establish_context/2`)
  carries none, and its caller revalidates it. A holder
  that keeps a session context — a mounted console, an open stream, a
  pending grant — asks `revalidate_session/1` for a fresh one before
  acting on it once `fresh?/1` says the context is past the bound.

  Refusals:

    * `:unauthenticated` — no token, not a session this server issued, or
      a token or webhook whose principal no longer stands where it was
      minted: a presented credential that opens nothing.
    * `:invalid_credential` / `:expired_credential` — a key or token that
      is not one of this server's, or one past its life.
    * `:revoked` / `:ip_not_allowed` — a key the store or its allowlist
      refuses.
    * `{:denied, ctx}` — a session whose person the door no longer
      admits. The context rides along for surfaces that forward it to the
      anonymous surface rather than halting.
    * `:suspended` — a frame credential whose frame the shell suspended, or
      a key a declared restore suspended until its person re-enables it.
    * `:no_athanor` — authenticated, but no athanor resolved.
    * `:not_member` / `:archived` / `:not_found` — the requested focus
      refused.
    * `:unavailable` — a transient store failure. Retryable: it must
      never read as "signed out" or bounce a person into a claim they
      already made.
    * `:identity_stale` — a session of a person whose identity is
      `remote`, whose head is past its freshness bound and could not be
      refreshed from their directory (`Sanctum.IdentityFreshness`). Their
      work pauses and the session stands: retryable, never a sign-out and
      never a denial.
    * `:identity_gone` — a session of a person whose account its
      directory answered gone: the mark retired every session of theirs,
      and nothing of theirs stands again.

  ## An account's session

  A session of a person admitted by their account (identity provenance
  `remote`) stands, at every establish and every revalidation alike, only
  on that account's fresh head (`Sanctum.IdentityFreshness.fresh?/3`): a
  head that cannot be confirmed fresh pauses the work as `:identity_stale`,
  and an account gone is refused `:identity_gone`. A refresh that removes
  the key a session was signed for, or a recovery, has already deleted the
  sessions it retired in its own transaction, and their memos are dropped
  once it committed (`drop_retired/3`). A local person's session never
  reads a directory. Every person is minted with their identity row, so a
  session or a paired device whose holder has none, whatever the id's
  shape, stands on nothing: the session is `:unauthenticated` and the
  device `:not_standing`, while a store that cannot answer is
  `:unavailable`.

  Inside a caller's transaction (a revalidation a write makes under its
  locks) the check reads the cached head alone and writes nothing: a head
  past its bound pauses the work without a directory read.
  """

  alias Sanctum.Context
  alias Sanctum.Session

  require Logger
  require Prima.TestSeam

  @type refusal ::
          :unauthenticated
          | :invalid_credential
          | :expired_credential
          | :revoked
          | :ip_not_allowed
          | {:denied, Context.t()}
          | :suspended
          | :no_athanor
          | :not_member
          | :archived
          | :not_found
          | :unavailable
          | :identity_stale
          | :identity_gone

  @typedoc """
  A paired device as `Sanctum.DeviceCerts` verified it: the certificate
  it stands under (nil for a renewal), its paired-client row, the
  identifier of the account its person's identity row names, and its
  person's `users` row and their athanor's row, read for this
  verification, and whether they hold the platform administrator's mark.
  """
  @type device :: %{
          required(:certificate) => Prima.DeviceCert.t() | nil,
          required(:identifier) => String.t(),
          required(:client) => map(),
          required(:user) => map(),
          required(:athanor) => map(),
          required(:platform_admin) => boolean()
        }

  @type credential ::
          {:session, String.t() | nil}
          | {:api_key, String.t()}
          | {:frame_credential, String.t()}
          | {:webhook, %{required(:slug) => String.t(), optional(atom()) => term()}}

  @doc """
  Establish the caller behind a session token.

  Options:

    * `:via` — the door the request came in by (`Prima.Via`), which the
      adapter that received it passes and the established context
      carries. Required: a missing or unknown door raises before any
      memo or store is read. The memo keeps no door, so a session
      established through one door and then another carries each in
      turn.
    * `:entry` — the listener that accepted the request
      (`Sanctum.ClientIp.ingress/1`), which the established context
      carries. A session is good only at its own address
      (`Sanctum.address/2`): one made at the other address, or a request
      with no entry, is `{:error, :unauthenticated}`, on a warm memo as on
      a cold read.
    * `:focus` — an athanor id to focus the established context on
      (`Context.focus/2`); how a nested view follows the page's focus.
    * `:refresh` — slide the session's expiry when due (default `true`),
      fire-and-forget under `Sanctum.TaskSupervisor`, so the write never
      blocks the hot path.
  """
  @spec establish(Prima.Instance.t(), credential() | String.t() | nil, keyword()) ::
          {:ok, Context.t()} | {:error, refusal()}
  def establish(%Prima.Instance{} = instance, credential, opts) when is_list(opts) do
    _via = Context.via!(Keyword.get(opts, :via))
    credential(instance, credential, opts)
  end

  # A bare token is a session token: what the browser cookie carries.
  defp credential(instance, token, opts) when is_binary(token) or is_nil(token),
    do: credential(instance, {:session, token}, opts)

  defp credential(_instance, {:session, token}, _opts) when token in [nil, ""],
    do: {:error, :unauthenticated}

  defp credential(instance, {:session, token}, opts) when is_binary(token) do
    ttl = memo_ttl_ms()

    # A cold page load establishes the same caller several times inside
    # a second (the plug, the dead render, the connected mount, the
    # nested topbar). The short memo collapses those to one pipeline
    # run. Only successes are cached, and every session mutation
    # (`Session.destroy/1`, `destroy_by_hash/1`,
    # `revoke_all_for_user/1`) calls `invalidate_hash/2`, so a revoked
    # session misses on its very next establish — the TTL
    # only bounds reads that race the mutation itself, and, on a peer,
    # an announcement the bus did not deliver. What is cached is an
    # AUTHORIZATION decision, so the TTL is a security bound and not a
    # tuning knob: it is how long a revoked authority may outlive its
    # revocation anywhere on the server — the same bound `fresh?/1` holds
    # a retained context to. At a TTL of 0 nothing is memoized
    # (`memoize/3`), so every establish runs the pipeline.
    key = memo_key(instance, token, opts)

    # A memo answers only the opening that wrote it: one of another
    # activation of this CYFR is a miss, and this establish replaces it.
    result =
      case Arca.Cache.get(key) do
        {:ok, %Context{instance: ^instance} = ctx} ->
          {:ok, ctx}

        _miss_or_other ->
          result = do_establish(instance, token, opts)

          with {:ok, ctx} <- result, do: memoize(key, ctx, ttl)
          result
      end

    # The memo answers before the pipeline, so the session's address and
    # installation are compared after both, and this request's door is
    # stamped after both: a context memoized at one address, or through
    # one installation, answers no request at the other, and none carries
    # the door of the request that memoized it.
    with {:ok, ctx} <- result, do: at_entry(ctx, opts)
  end

  defp credential(instance, {:api_key, raw}, opts) when is_binary(raw) do
    case Sanctum.ApiKey.validate(instance, raw, client_ip: Keyword.get(opts, :client_ip)) do
      {:ok, metadata} ->
        ctx =
          instance
          |> Sanctum.ApiKey.context_from_metadata(metadata, Keyword.fetch!(opts, :via))
          |> entered(opts)

        # A key that validates stands on an open athanor of its own
        # (`Sanctum.ApiKey.validate/3` refuses a closed channel), so its
        # context names one.
        {:ok, validated(ctx)}

      {:error, reason} ->
        {:error, api_key_refusal(reason)}
    end
  end

  defp credential(instance, {:frame_credential, bearer}, opts) when is_binary(bearer) do
    case Sanctum.TinctureAuth.verify_frame_credential(instance, bearer,
           client_ip: Keyword.get(opts, :client_ip),
           entry: Keyword.get(opts, :entry),
           held: Keyword.get(opts, :held, false)
         ) do
      {:ok, authority} ->
        ctx =
          Context.build(
            instance: instance,
            user_id: authority.user_id,
            namespace: Sanctum.Namespace.lookup(instance, authority.user_id),
            athanor_id: authority.athanor_id,
            permissions: frame_permissions(authority.credential_binding),
            scope: :athanor,
            auth_method: :tincture,
            credential_binding: authority.credential_binding,
            credential_deadline: authority.deadline,
            client_ip: Keyword.get(opts, :client_ip),
            entry: Keyword.get(opts, :entry),
            frame: frame_of(authority),
            # The opening's thread is the row's, so a renewal or a resume
            # of the bearer never moves it.
            frame_thread: authority.thread || :unbound,
            frame_ref: authority.reference,
            frame_credential: authority.id,
            via: Keyword.fetch!(opts, :via),
            authenticated: true
          )

        with :ok <- tenant_ok(ctx), do: {:ok, validated(ctx)}

      {:error, reason} ->
        {:error, frame_refusal(reason)}
    end
  end

  defp credential(instance, {:webhook, %{slug: slug} = webhook}, opts) when is_binary(slug) do
    # The stored row must not remain a standing execution channel once its
    # athanor is archived or its creator denied here.
    if Sanctum.Tenancy.channel_active?(instance, webhook.athanor_id, webhook.created_by) do
      ctx =
        Context.build(
          instance: instance,
          user_id: "webhook:#{webhook.slug}",
          # Identity-only (not path-bearing): the creator's, for attribution.
          namespace: Sanctum.Namespace.lookup(instance, webhook.created_by),
          permissions: [:execute],
          athanor_id: webhook.athanor_id,
          auth_method: :webhook,
          # The hook is its creator's: its runs ask its creator
          # (`Sanctum.Questions`), whose answers choose the entries they use.
          authenticated: true,
          request_id: Keyword.get(opts, :request_id),
          entry: Keyword.get(opts, :entry),
          via: Keyword.fetch!(opts, :via)
        )

      with :ok <- tenant_ok(ctx), do: {:ok, validated(ctx)}
    else
      {:error, :unauthenticated}
    end
  end

  # The key store's answers, in this module's vocabulary. A malformed key
  # and an unknown one read alike, as the store already takes care they do;
  # a key a declared restore suspended says it waits, to its holder alone.
  defp api_key_refusal(reason) when reason in [:invalid_key_format, :invalid_key],
    do: :invalid_credential

  defp api_key_refusal(reason) when reason in [:revoked, :channel_closed], do: :revoked
  defp api_key_refusal(:suspended), do: :suspended

  defp api_key_refusal(:ip_not_allowed), do: :ip_not_allowed
  defp api_key_refusal(:database_error), do: :unavailable

  @doc """
  Establish a paired device's context from what `Sanctum.DeviceCerts`
  verified and read for it (`t:device/0`; `request_id:` and `client_ip:`
  for the connection): its one caller. It trusts that caller, which
  verified the device's proof of possession on its channel and its
  certificate, and read the paired client and its person and athanor
  from the store. It reads nothing from the store itself, and checks
  that the rows it is handed agree with each other: one active device client of that person
  in that athanor, the client a key of the account, the person and the
  athanor active and theirs, and the certificate, when there is one,
  naming that client, athanor, key and account. Rows that do not agree
  are `{:error, :unauthenticated}`.

  The context is the person's own interactive client there
  (`auth_method: :device`, its `client_id`, `origin: :interactive`),
  whose credential deadline is the certificate's expiry and whose
  credential binding is the device's (`source_kind: :device`, naming the
  client, its key's `kid` and the head the certificate was issued
  under), so a credential issued from it holds that client
  (`Sanctum.Issuance`). A renewal's
  context carries no certificate and so no deadline: it is the fixed
  renewal exchange's, and the one operation it is used for,
  `Sanctum.Pairing.renew/2`, takes no other. Nothing is memoized: the
  channel reads it all again on every request.

  It holds a signed-in person's permissions (`Context.person_permissions/0`)
  and nothing more: connecting a device grants no authority the person's
  session lacks.

  Host's export roster (`Cyfr.Boundaries`) does not name this function.
  """
  @spec establish_device(Prima.Instance.t(), device(), keyword()) ::
          {:ok, Context.t()} | {:error, refusal()}
  def establish_device(instance, %{client: client} = device, opts)
      when is_map(client) and is_list(opts) do
    via = Context.via!(Keyword.get(opts, :via))

    if device_stands?(device) do
      ctx =
        Context.build(
          instance: instance,
          user_id: client.user_id,
          email: device.user.email,
          provider: "device",
          namespace: device.user.namespace,
          athanor_id: client.athanor_id,
          permissions: Context.person_permissions(),
          scope: :athanor,
          auth_method: :device,
          client_id: client.id,
          credential_binding: device_binding(device),
          credential_deadline: device_deadline(device.certificate),
          platform_admin: device.platform_admin,
          origin: :interactive,
          via: via,
          request_id: Keyword.get(opts, :request_id),
          client_ip: Keyword.get(opts, :client_ip),
          entry: Keyword.get(opts, :entry),
          authenticated: true
        )

      with :ok <- tenant_ok(ctx), do: {:ok, validated(ctx)}
    else
      {:error, :unauthenticated}
    end
  end

  # The rows a device's verification read agree with each other, as they
  # were read (nothing is read here): one active device client of the
  # person in the athanor that is a key of their account, the person and
  # the athanor active, the athanor theirs, and the certificate, when there
  # is one, naming that client, athanor, key and account.
  defp device_stands?(
         %{
           certificate: certificate,
           client:
             %{
               id: client_id,
               user_id: user_id,
               athanor_id: athanor_id,
               standing: "active",
               source_kind: "device_cert",
               kid: kid
             } = client,
           user: %{id: user_id, status: "active", security_generation: user_generation},
           athanor: %{
             id: athanor_id,
             owner_user_id: user_id,
             status: "active",
             security_generation: athanor_generation
           },
           platform_admin: platform_admin
         } = device
       )
       when is_binary(client_id) and is_binary(user_id) and is_binary(athanor_id) and
              is_binary(kid) and is_integer(user_generation) and
              is_integer(athanor_generation) and is_boolean(platform_admin) do
    certifies?(certificate, client, Map.get(device, :identifier))
  end

  defp device_stands?(_device), do: false

  defp certifies?(_certificate, _client, identifier) when not is_binary(identifier), do: false
  defp certifies?(nil, _client, _identifier), do: true

  defp certifies?(%Prima.DeviceCert{} = certificate, client, identifier) do
    certificate.client_id == client.id and certificate.athanor == client.athanor_id and
      certificate.kid == client.kid and certificate.identifier == identifier
  end

  defp certifies?(_certificate, _client, _identifier), do: false

  # What the device's context was read against
  # (`t:Sanctum.Context.credential_binding/0`): the person's and the
  # athanor's generations, the paired client the context stands on, its
  # key's `kid`, and the head its certificate was issued under (nil for a
  # renewal's context, which stands under no certificate). An issuance from
  # it locks and rereads them all, the client after the person and
  # athanor, so a revocation that commits after this verification and
  # before the issuance refuses it (`Sanctum.Issuance`).
  defp device_binding(device) do
    %{
      source_kind: :device,
      source_id: device.client.id,
      user_generation: device.user.security_generation,
      athanor_generation: device.athanor.security_generation,
      kid: device.client.kid,
      head: device.certificate && device.certificate.head
    }
  end

  defp device_deadline(nil), do: nil

  defp device_deadline(%Prima.DeviceCert{expires_at: expires_at}),
    do: DateTime.from_unix!(expires_at, :millisecond)

  # The frame a frame credential's context carries, from its row: a
  # visit's names the share its row names (`share_id`), and no other
  # frame carries the key.
  defp frame_of(authority) do
    frame = %{
      id: authority.id,
      frame_id: authority.frame_id,
      reference: authority.reference,
      version_digest: authority.version_digest,
      mode: authority.mode
    }

    case authority do
      %{share: share} when is_binary(share) -> Map.put(frame, :share_id, share)
      _no_share -> frame
    end
  end

  # A frame acts as its person, whose session holds every person
  # permission; what it may reach of them is its tincture's declaration,
  # which the data routes hold it to before anything is dispatched. A
  # frame minted under a key carries none: the key's own scopes are not
  # read here, and a frame is never wider than its source.
  defp frame_permissions(%{source_kind: :session}), do: Context.person_permissions()
  defp frame_permissions(_binding), do: []

  # The frame credential's refusals, in this module's vocabulary: a source
  # or standing that no longer holds is a presented credential that opens
  # nothing.
  # A paused identity pauses the frame its session minted: retryable, and
  # no more a retired source than the session is.
  defp frame_refusal(reason)
       when reason in [
              :invalid_credential,
              :expired_credential,
              :suspended,
              :revoked,
              :ip_not_allowed,
              :identity_stale,
              :unavailable
            ],
       do: reason

  defp frame_refusal(_retired), do: :unauthenticated

  @doc """
  Whether the source a derived credential names still stands: the one
  authoritative check behind every tincture asset and frame credential, at
  mint and at every use. Never answered from the establish memo.

  `claims` name the person, the athanor and their generations as read at
  mint and the source credential (`:session` with its base64url token
  hash, or `:api_key` with its row id). The rows are locked and reread in
  the standing order (`Arca.CredentialBindings.check/3`), with the
  database's own time read after the locks, and must hold:

    * the person exists, is active, at the generation read — a person
      denied and allowed again is a new generation;
    * the athanor exists, is active, at the generation read, and is the
      person's own (its `owner_user_id`) — an athanor archived and
      reopened is a new generation;
    * a session source still exists for this person, has not expired,
      and was made at the address of `entry:`, the listener the use came
      in by, so a credential derived from a session at one address stands
      at no other; a key source is unrevoked, the athanor's, the person's,
      and its allowlist admits `client_ip:`.

  A session source of a remote person stands, as the session itself does
  (the module doc), only on that person's fresh account head. The head is
  read after the locked check and outside its transaction, since a head
  past its bound reads the directory. A head that cannot be confirmed
  fresh pauses the credential as `:identity_stale`; an account gone is
  refused as a retired source is, `:not_standing`.

  `{:ok, %{now: now, source_expires_at: expiry | nil}}`, or a refusal:
  `:not_standing`, `:not_member` (the athanor is not the person's),
  `:ip_not_allowed`, `:identity_stale`, or
  `:unavailable` when the store cannot answer — never read as either
  verdict.
  """
  @spec derived_standing(Prima.Instance.t(), map(), keyword()) ::
          {:ok, %{now: DateTime.t(), source_expires_at: DateTime.t() | nil}}
          | {:error,
             :not_standing
             | :not_member
             | :ip_not_allowed
             | :identity_stale
             | :unavailable}
  def derived_standing(%Prima.Instance{} = instance, claims, opts \\ []) do
    binding = %{
      user_id: claims.user_id,
      athanor_id: claims.athanor_id,
      source: source_row(claims)
    }

    case Arca.CredentialBindings.check(Prima.Actor.system(instance), binding,
           verify:
             &derived_policy(
               instance,
               &1,
               claims,
               Keyword.get(opts, :client_ip),
               Keyword.get(opts, :entry)
             )
         ) do
      {:ok, standing} ->
        derived_identity(instance, claims, standing)

      {:error, :database_error} ->
        {:error, :unavailable}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A session source is its person's: a remote person's stands on their
  # account's fresh head, as their session does at its revalidation. A
  # key source is the athanor's channel and survives a removed key.
  defp derived_identity(instance, %{source_kind: :session, user_id: user_id} = claims, standing) do
    with {:session, hash} when hash != <<>> <- source_row(claims),
         :ok <- identity_current(instance, user_id, hash) do
      {:ok, standing}
    else
      {:error, reason} when reason in [:identity_stale, :unavailable] -> {:error, reason}
      _retired -> {:error, :not_standing}
    end
  end

  defp derived_identity(_instance, _claims, standing), do: {:ok, standing}

  defp source_row(%{source_kind: :session, source_id: id}) do
    case Base.url_decode64(id, padding: false) do
      {:ok, hash} -> {:session, hash}
      :error -> {:session, <<>>}
    end
  end

  defp source_row(%{source_kind: :api_key, source_id: id}), do: {:api_key, id}

  defp derived_policy(instance, rows, claims, client_ip, entry) do
    with :ok <- derived_person(rows.user, claims),
         :ok <- derived_athanor(rows.athanor, claims),
         :ok <- derived_focus(rows.athanor, claims),
         {:ok, expires_at} <-
           derived_source(instance, rows.source, rows.now, claims, {client_ip, entry}) do
      {:ok, %{now: rows.now, source_expires_at: expires_at}}
    end
  end

  defp derived_person(%{status: "active", security_generation: generation}, %{
         user_generation: generation
       }),
       do: :ok

  defp derived_person(_user, _claims), do: {:error, :not_standing}

  defp derived_athanor(%{status: "active", security_generation: generation}, %{
         athanor_generation: generation
       }),
       do: :ok

  defp derived_athanor(_athanor, _claims), do: {:error, :not_standing}

  # Every derived credential names an athanor (`derived_athanor/2`), and
  # stands there only while the athanor is the person's own: the platform
  # administrator's capability reaches no other athanor.
  defp derived_focus(%{owner_user_id: user_id}, %{user_id: user_id}), do: :ok
  defp derived_focus(_athanor, _claims), do: {:error, :not_member}

  defp derived_source(
         instance,
         %{kind: :session, row: %{user_id: user_id} = row},
         now,
         %{
           user_id: user_id
         },
         {_client_ip, entry}
       ) do
    if DateTime.compare(row.expires_at, now) == :gt and is_binary(row.address) and
         row.address == Sanctum.address(instance, entry),
       do: {:ok, row.expires_at},
       else: {:error, :not_standing}
  end

  defp derived_source(
         _instance,
         %{
           kind: :api_key,
           row:
             %{revoked: false, suspended: false, athanor_id: athanor_id, created_by: user_id} =
               row
         },
         _now,
         %{athanor_id: athanor_id, user_id: user_id},
         {client_ip, _entry}
       ) do
    case Sanctum.ApiKey.decode_allowlist(row.ip_allowlist) do
      :corrupt -> {:error, :ip_not_allowed}
      allowlist when allowlist in [nil, []] -> {:ok, nil}
      allowlist when is_binary(client_ip) and is_list(allowlist) -> allowed(client_ip, allowlist)
      _ -> {:error, :ip_not_allowed}
    end
  end

  defp derived_source(_instance, _source, _now, _claims, _client_ip), do: {:error, :not_standing}

  defp allowed(client_ip, allowlist) do
    if Sanctum.ApiKey.ip_allowed?(client_ip, allowlist),
      do: {:ok, nil},
      else: {:error, :ip_not_allowed}
  end

  defp do_establish(instance, token, opts) do
    case Session.load_sliding(instance, token, Keyword.fetch!(opts, :via)) do
      {:ok, %Context{} = ctx, due} ->
        with {:ok, established} <- establish_context(ctx, opts),
             :ok <-
               identity_current(instance, established.user_id, established.session_token_hash) do
          upkeep(instance, token, due, opts)
          {:ok, validated(established)}
        end

      {:error, reason} when reason in [:namespace_unavailable, :database_error] ->
        {:error, :unavailable}

      {:error, _reason} ->
        {:error, :unauthenticated}
    end
  end

  @doc """
  Establish a Context that already exists — a loaded session's, read from
  the store by its row key (`Sanctum.Session.load_by_hash/3`), so nothing
  about its standing can be assumed done.

  An unauthenticated context is `{:denied, ctx}` — the door stopped
  admitting its person after the session was minted — and so is one whose
  id names nobody (`Sanctum.Tenancy.resolve_status/2`'s `:not_standing`).
  `opts`: `:focus`, `:via`, the door of the request it is established
  for, and `:entry`, its listener, both of which the context carries: a
  session made at another address, or a request with no entry, is
  `{:error, :unauthenticated}` (`establish/3`). A missing or unknown door
  raises before anything else is read, and a denied context carries the
  door too.
  """
  @spec establish_context(Context.t(), keyword()) :: {:ok, Context.t()} | {:error, refusal()}
  def establish_context(%Context{} = ctx, opts) when is_list(opts) do
    established(%{ctx | via: Context.via!(Keyword.get(opts, :via))}, opts)
  end

  defp established(%Context{authenticated: false} = ctx, _opts) do
    {:error, {:denied, ensure_namespace(ctx)}}
  end

  defp established(%Context{} = ctx, opts) do
    # Distinguish a retryable read failure from having no athanor.
    with {:ok, ctx} <- at_entry(ctx, opts),
         {:ok, ctx} <- resolve(ctx),
         ctx = ensure_namespace(ctx),
         :ok <- tenant_ok(ctx),
         {:ok, ctx} <- focus(ctx, Keyword.get(opts, :focus)) do
      {:ok, ctx}
    end
  end

  defp resolve(ctx) do
    case Sanctum.Tenancy.resolve_status(ctx) do
      {:ok, ctx} ->
        {:ok, ctx}

      # An id that names nobody stands nowhere, as a denied person does.
      {:error, :not_standing} ->
        {:error, {:denied, ensure_namespace(%{ctx | authenticated: false})}}

      {:error, :unavailable} ->
        {:error, :unavailable}
    end
  end

  @typedoc "Why a retained session context no longer stands."
  @type revalidation_refusal ::
          :unauthenticated
          | :not_standing
          | :not_member
          | :unavailable
          | :identity_stale
          | :identity_gone

  @doc """
  Revalidate a context a holder has kept since it was established: the
  one check a long-lived surface (a mounted console, an open stream, a
  pending grant) runs before acting on a context it did not just get.

  For a session-backed context (a `:session` credential binding, or a
  session row key) it rereads, under the standing lock order
  (`Arca.CredentialBindings.check/3`, never the establish memo), the
  session row the context's hash names — it must exist, be unexpired and
  belong to the same person — and the person's standing, and the focused
  athanor's; then rebuilds the context from the stored session and the
  person's current row (`Sanctum.Session.load_by_hash/3`) and
  focuses it again on the athanor the caller had in focus
  (`Sanctum.Context.focus/2`). The result carries the caller's request
  correlation and plane, never more permission than the caller held, and
  a new `validated_at`. A focus refusal rereads session standing, so a
  denial that ended the session during the rebuild is answered as a
  retired session rather than only a lost focus.

  Refusals, each distinct:

    * `:unauthenticated` — the session is gone, expired or another
      person's, or the context names a session binding with no row key.
    * `:not_standing` — the person is denied or no longer exists.
    * `:not_member` — the focused athanor is archived, gone or no longer
      the caller's to focus. The session's own default athanor is never
      substituted.
    * `:unavailable` — the store could not answer; never a verdict.
    * `:identity_stale` — a remote person's identity head could not be
      confirmed fresh (the module doc): the work pauses, and the session
      stands.
    * `:identity_gone` — the person's account is gone at its directory.

  A remote person's session is held to their account's fresh head as
  well, as the module doc says: an account gone is refused
  `:identity_gone`.

  An API-key context is held to its key the same way: the key row, its
  creator and its athanor are reread under the same lock — the key
  unrevoked, still the athanor's and the creator's, its allowlist admitting
  the caller's address, the athanor active and the creator not denied (the
  rules the key was established under) — and the context comes back with
  a new `validated_at`, or `:unauthenticated` for a key that no longer
  admits the caller and `:not_standing` for an athanor or creator that no
  longer stands.

  A paired device's context is held to its paired client the same way
  (`Sanctum.DeviceCerts.client_standing/1`): past its certificate's
  expiry it is refused as an expired session is, `:unauthenticated`; a
  client revoked, or a person denied, gone from the athanor or in an
  archived one, is `:not_standing`; and it comes back with a new
  `validated_at` while it stands. So work a device started and something
  else holds (a pending OAuth grant, say) is refused at its recheck once
  the device is revoked or its certificate expired. A remote person's
  device is held to their identity's head as their session is: past its
  bound with the directory unable to refresh it, the work pauses as
  `:identity_stale` and the pairing stands. A head that moved retires the
  device's certificate, which its next request's check refuses
  (`Sanctum.DeviceCerts.verify_request/2`).

  Any other context — a frame's, a webhook, the system's own — keeps its establishment contract and is
  answered `{:ok, ctx}` unchanged.
  """
  @spec revalidate_session(Context.t()) ::
          {:ok, Context.t()} | {:error, revalidation_refusal()}
  def revalidate_session(%Context{} = ctx) do
    case holder(ctx) do
      {:session, hash} -> revalidate_stored(ctx, hash)
      {:api_key, id} -> revalidate_key(ctx, id)
      :device -> revalidate_device(ctx)
      :other -> {:ok, ctx}
      :unbound -> {:error, :unauthenticated}
    end
  end

  @doc """
  Whether `ctx` was validated within the caller bound, 2 s (a release
  uses that value and never reads `:caller_memo_ttl_ms`, a test seam only
  a test build reads, `Prima.TestSeam.value/2`): a holder acts on a fresh
  context as it is and revalidates one that is not
  (`revalidate_session/1`). It is the establish memo's own TTL — one
  bound on how long a read of the store is trusted, whether a memo or a
  holder keeps it. The bound runs from `validated_at`, the last time the
  store was read for this context, so reusing a context never extends
  it. A context no one validated is never fresh, and neither is one
  whose validation lies in the future: the elapsed time must be at least
  zero and under the bound. The bound runs on this node's wall clock —
  a context never leaves the node that validated it — so a backward
  clock step can only shorten it, never extend it.
  """
  @spec fresh?(Context.t()) :: boolean()
  def fresh?(%Context{validated_at: %DateTime{} = at}) do
    elapsed = DateTime.diff(now(), at, :millisecond)
    elapsed >= 0 and elapsed < memo_ttl_ms()
  end

  def fresh?(%Context{}), do: false

  # 2 s in every release; the bound is a test seam only a test build reads.
  # `Sanctum.Link` memoizes a peer's reach for the same bound.
  @doc false
  @spec memo_ttl_ms() :: non_neg_integer()
  def memo_ttl_ms,
    do:
      Prima.TestSeam.value(2_000, fn ->
        Application.get_env(:sanctum, :caller_memo_ttl_ms, 2_000)
      end)

  @doc """
  Whether the person `user_id` stands on this CYFR now, read from the
  store and from no context: their row is `active`. A person with no row
  or denied does not stand; a store that cannot answer is
  `{:error, :unavailable}`, never a standing.

  It is the one read of a person's standing beside a context of their
  own: `Sanctum.Shares` asks it of a share's recipient and its owner when
  it discovers a share for a person and when it resolves one for a use.
  """
  @spec stands?(Prima.Instance.t(), String.t()) :: {:ok, boolean()} | {:error, :unavailable}
  def stands?(instance, user_id) when is_binary(user_id) and user_id != "" do
    case Sanctum.Tenancy.Users.get(instance, user_id) do
      {:ok, %{status: "active"}} -> {:ok, true}
      {:ok, _not_active} -> {:ok, false}
      {:error, :not_found} -> {:ok, false}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  def stands?(_instance, _no_person), do: {:ok, false}

  # Which credential the context holds, as far as revalidation goes. A
  # frame credential is a derived credential held to its own rows at every
  # use (`derived_standing/3`), whatever its source was; a context that
  # names a session — by binding or by row key — is revalidated from that
  # session and nothing else, so a binding without its key refuses rather
  # than passing as some other kind.
  defp holder(%Context{auth_method: :device}), do: :device
  defp holder(%Context{auth_method: :tincture}), do: :other
  defp holder(%Context{auth_method: :api_key} = ctx), do: key_holder(ctx)

  defp holder(%Context{session_token_hash: hash, credential_binding: binding} = ctx) do
    if session_binding?(binding) or not is_nil(hash),
      do: session_holder(ctx),
      else: :other
  end

  defp session_binding?(%{source_kind: :session}), do: true
  defp session_binding?(_binding), do: false

  defp session_holder(%Context{
         auth_method: :session,
         session_token_hash: hash,
         credential_binding: binding
       })
       when is_binary(hash) and hash != "" do
    if binding_names?(binding, hash), do: {:session, hash}, else: :unbound
  end

  defp session_holder(%Context{}), do: :unbound

  # The binding and the row key are stamped together by the one session
  # assembly; a context where they disagree is not that assembly's.
  defp binding_names?(nil, _hash), do: true

  defp binding_names?(%{source_kind: :session, source_id: id}, hash),
    do: id == Base.url_encode64(hash, padding: false)

  defp binding_names?(_binding, _hash), do: false

  # A key context names its row; a binding, when the key has one, names
  # the same row.
  defp key_holder(%Context{api_key_id: id, credential_binding: binding})
       when is_binary(id) and id != "" do
    case binding do
      nil -> {:api_key, id}
      %{source_kind: :api_key, source_id: ^id} -> {:api_key, id}
      _other -> :unbound
    end
  end

  defp key_holder(%Context{}), do: :unbound

  defp revalidate_stored(ctx, hash) do
    with :ok <- stored_standing(ctx, hash),
         {:ok, rebuilt} <- reload(ctx.instance, hash, ctx.via),
         {:ok, rebuilt} <- at_entry(rebuilt, entry: ctx.entry, peer: ctx.peer, via: ctx.via),
         :ok <- same_person(rebuilt, ctx),
         :ok <- identity_current(ctx.instance, rebuilt.user_id, hash),
         {:ok, focused} <- refocus(rebuilt, ctx) do
      {:ok, carried(focused, ctx)}
    end
  end

  @doc """
  The identifier of the account a session's or a paired device's holder
  `user_id` stands on, read from their identity row. Every person is
  minted with that row, so a holder without one, whatever its id's shape,
  is damage: logged and refused as `refusal`. A store that cannot answer
  refuses nothing: `:unavailable`, and the work pauses.
  """
  @spec holder_identity(Prima.Instance.t(), String.t(), refusal) ::
          {:ok, String.t()} | {:error, refusal | :unavailable}
        when refusal: atom()
  def holder_identity(instance, user_id, refusal) when is_binary(user_id) and is_atom(refusal) do
    case Arca.PersonIdentities.get(Prima.Actor.system(instance), user_id) do
      {:ok, %{identifier: identifier}} ->
        {:ok, identifier}

      {:error, :not_found} ->
        Logger.error(
          "[Sanctum.Caller] holder #{user_id} has no identity row; refusing as #{refusal}"
        )

        {:error, refusal}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # A person's session stands only on their account's fresh head
  # (`Sanctum.IdentityFreshness.fresh?/3`): past the bound with the
  # directory unable to refresh it, the work pauses as `:identity_stale`,
  # and the session stays; an account gone is refused `:identity_gone`.
  # The refresh's walk retires a session its removed key signed for, and
  # every session of the person on a recovery, so the session is read
  # again once the head is fresh: a session the refresh just retired
  # stands for nothing, whatever was loaded before it. A holder without
  # an identity row stands on nothing (`holder_identity/3`).
  defp identity_current(instance, user_id, hash) when is_binary(user_id) and is_binary(hash) do
    with {:ok, identifier} <- holder_identity(instance, user_id, :unauthenticated),
         :ok <- account_current(instance, identifier),
         do: session_survives(instance, hash)
  end

  defp identity_current(_instance, _user_id, _hash), do: {:error, :unauthenticated}

  defp session_survives(instance, hash) do
    case Arca.SessionStorage.get_session(instance, hash) do
      {:ok, _row} -> :ok
      {:error, :not_found} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp account_current(instance, identifier) do
    case Sanctum.IdentityFreshness.fresh?(instance, identifier, []) do
      {:ok, _head} -> :ok
      {:refused, reason} -> {:error, reason}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  # The session, the person and the focused athanor, locked and reread in
  # the standing order with the database's own time read after the locks.
  defp stored_standing(ctx, hash) do
    binding = %{
      user_id: ctx.user_id,
      athanor_id: ctx.athanor_id,
      source: {:session, hash}
    }

    case Arca.CredentialBindings.check(Prima.Actor.system(ctx.instance), binding,
           verify: &session_standing(&1, ctx)
         ) do
      :ok ->
        :ok

      {:error, reason} when reason in [:unauthenticated, :not_standing, :not_member] ->
        {:error, reason}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp session_standing(rows, ctx) do
    with :ok <- stored_session(rows.source, rows.now, ctx.user_id),
         :ok <- standing_person(rows.user) do
      standing_athanor(rows.athanor, ctx.athanor_id)
    end
  end

  defp stored_session(
         %{kind: :session, row: %{user_id: user_id, expires_at: expires_at}},
         now,
         user_id
       ) do
    if DateTime.compare(expires_at, now) == :gt, do: :ok, else: {:error, :unauthenticated}
  end

  defp stored_session(_source, _now, _user_id), do: {:error, :unauthenticated}

  defp standing_person(%{status: "active"}), do: :ok
  defp standing_person(_user), do: {:error, :not_standing}

  defp standing_athanor(_athanor, nil), do: :ok
  defp standing_athanor(%{status: "active"}, _athanor_id), do: :ok
  defp standing_athanor(_athanor, _athanor_id), do: {:error, :not_member}

  # A paired device's certificate deadline on this node's clock, then its
  # person's account head, then its paired client and its person's
  # athanor, read from the store after the refresh, whose walk may have
  # retired the client. Nothing is rebuilt: everything the context carries
  # is the client row's.
  defp revalidate_device(%Context{credential_deadline: deadline} = ctx) do
    if expired?(deadline) do
      {:error, :unauthenticated}
    else
      with :ok <- device_identity(ctx.instance, ctx.user_id),
           :ok <- client_stands(ctx) do
        {:ok, validated(ctx)}
      end
    end
  end

  defp client_stands(ctx) do
    case Sanctum.DeviceCerts.client_standing(ctx) do
      :ok -> :ok
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _ended} -> {:error, :not_standing}
    end
  end

  # A person's device stands on their account's fresh head as their session
  # does: past the bound with the directory unable to refresh it, the work
  # pauses and the pairing stands. A holder without an identity row stands
  # on nothing (`holder_identity/3`).
  defp device_identity(instance, user_id) when is_binary(user_id) do
    with {:ok, identifier} <- holder_identity(instance, user_id, :not_standing),
         do: account_current(instance, identifier)
  end

  defp device_identity(_instance, _user_id), do: {:error, :not_standing}

  defp expired?(%DateTime{} = deadline), do: DateTime.compare(now(), deadline) != :lt
  defp expired?(nil), do: false

  # The key row, its creator and its athanor, locked and reread in the
  # standing order; nothing is rebuilt, since everything a key's context
  # carries is the key row's.
  defp revalidate_key(ctx, id) do
    binding = %{
      user_id: ctx.user_id || "",
      athanor_id: ctx.athanor_id,
      source: {:api_key, id}
    }

    case Arca.CredentialBindings.check(Prima.Actor.system(ctx.instance), binding,
           verify: &key_standing(&1, ctx)
         ) do
      :ok ->
        {:ok, validated(ctx)}

      {:error, reason} when reason in [:unauthenticated, :not_standing] ->
        {:error, reason}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp key_standing(rows, ctx) do
    with :ok <- stored_key(rows.source, ctx),
         :ok <- key_creator(rows.user, ctx.user_id) do
      key_athanor(rows.athanor)
    end
  end

  defp stored_key(
         %{
           kind: :api_key,
           row:
             %{revoked: false, suspended: false, athanor_id: athanor_id, created_by: creator} =
               row
         },
         %Context{athanor_id: athanor_id, user_id: creator, client_ip: client_ip}
       ) do
    case Sanctum.ApiKey.decode_allowlist(row.ip_allowlist) do
      :corrupt ->
        {:error, :unauthenticated}

      allowlist when allowlist in [nil, []] ->
        :ok

      allowlist when is_list(allowlist) and is_binary(client_ip) ->
        if Sanctum.ApiKey.ip_allowed?(client_ip, allowlist),
          do: :ok,
          else: {:error, :unauthenticated}

      _unprovable ->
        {:error, :unauthenticated}
    end
  end

  defp stored_key(_source, _ctx), do: {:error, :unauthenticated}

  # The channel rule a key stands by (`Sanctum.Tenancy.channel_active?/3`):
  # its creator not denied. A creator that names no row stands only as one
  # of the server's own principals.
  defp key_creator(%{status: "denied"}, _user_id), do: {:error, :not_standing}
  defp key_creator(%{}, _user_id), do: :ok

  defp key_creator(nil, user_id) do
    if Sanctum.Tenancy.synthetic_principal?(user_id), do: :ok, else: {:error, :not_standing}
  end

  defp key_athanor(%{status: "active"}), do: :ok
  defp key_athanor(_athanor), do: {:error, :not_standing}

  defp reload(instance, hash, via) do
    case Session.load_by_hash(instance, hash, via) do
      {:ok, %Context{} = rebuilt} -> {:ok, rebuilt}
      {:error, :invalid_session} -> {:error, :unauthenticated}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp same_person(%Context{user_id: user_id, authenticated: true}, %Context{user_id: user_id}),
    do: :ok

  defp same_person(%Context{user_id: user_id}, %Context{user_id: user_id}),
    do: {:error, :not_standing}

  defp same_person(_rebuilt, _ctx), do: {:error, :unauthenticated}

  # The caller's focus, authorized again as any focus is; a refusal is the
  # caller's focus lost, never a move to the session's default athanor.
  defp refocus(rebuilt, %Context{athanor_id: nil}), do: {:ok, rebuilt}

  defp refocus(rebuilt, %Context{} = held) do
    case Context.focus(rebuilt, held.athanor_id) do
      {:ok, focused} ->
        {:ok, focused}

      {:error, :unavailable} ->
        {:error, :unavailable}

      {:error, _refused} ->
        # A denial can retire the session after the reload. That ended
        # session takes precedence over a lost focus;
        # rereading standing can only refine the refusal, never admit it.
        with :ok <- stored_standing(held, held.session_token_hash),
             do: {:error, :not_member}
    end
  end

  # What the caller brought that the stored session does not say: its
  # request correlation and the admission it is inside, the origin that
  # admission stamped and the door it came in by, the frame a call came from (its thread, its
  # tincture's reference and its credential's row), the paired client and the pending confirmation
  # it names, its address, a guest plane it cannot leave, and no
  # permission it did not already hold.
  defp carried(%Context{} = fresh, %Context{} = held) do
    fresh = %{
      fresh
      | request_id: held.request_id,
        call_id: held.call_id,
        origin: held.origin,
        via: held.via,
        frame_thread: held.frame_thread,
        frame_ref: held.frame_ref,
        frame_credential: held.frame_credential,
        client_id: held.client_id,
        confirmation_id: held.confirmation_id,
        client_ip: held.client_ip,
        entry: held.entry,
        permissions: narrowed(fresh.permissions, held.permissions),
        validated_at: now()
    }

    if held.plane == :guest, do: Context.enter_guest(fresh), else: fresh
  end

  defp narrowed(fresh, held) do
    if MapSet.member?(held, :*), do: fresh, else: MapSet.intersection(fresh, held)
  end

  defp validated(%Context{} = ctx), do: %{ctx | validated_at: now()}

  defp now, do: DateTime.utc_now()

  @doc """
  Drop every established-context memo for a session row key, on this
  member and on every other.

  Called by the session mutations (`Sanctum.Session.destroy/1`,
  `destroy_by_hash/1`, `revoke_all_for_user/1`,
  `invalidate_memo_for_user/1` — which is what archiving an athanor uses)
  so a revoked session is a next-request fact rather than a
  TTL-bounded one — the same invalidate-on-write discipline
  `Sanctum.Namespace.invalidate/2` applies to its cache.

  The memo table is each member's own, so this member's copy goes first
  and synchronously, before this returns: the caller is usually mid-way
  through an authorization change and must not depend on a round trip.
  The rest of the server is reached by announcement — a foundation below
  the host emits telemetry and the host puts it on the bus
  (`Cyfr.StandingWatch`). A delivery that never arrives leaves a peer
  serving its memo for the rest of its TTL and no longer: the TTL is the
  bound, the announcement is what makes the usual case immediate.
  """
  @spec invalidate_hash(Prima.Instance.t(), binary()) :: :ok
  def invalidate_hash(instance, hash) when is_binary(hash) do
    drop_memo(instance, hash)
    Sanctum.Telemetry.caller_invalidated(instance, hash)
  end

  @doc """
  Let go of the sessions a refreshed account head retired: the head's
  walk deleted every session bound to a key it removed, and a recovery's
  every session of the person, in its own transaction
  (`Arca.DirectoryHeads`), and once that committed the revocation is
  announced for each person in `user_ids`, so their mounted views let go,
  and then each session's memo is dropped on this member and announced to
  the rest (`invalidate_hash/2`). Called by
  `Sanctum.IdentityFreshness` after every refresh that retired sessions.
  """
  @spec drop_retired(Prima.Instance.t(), [String.t()], [binary()]) :: :ok
  def drop_retired(instance, user_ids, hashes) when is_list(user_ids) and is_list(hashes) do
    # A key removed from the account, or a recovery replacing them all,
    # announced before each memo's drop so a page whose session went hears
    # why first (`Sanctum.Session.announce_revoked/4`).
    Enum.each(
      user_ids,
      &Sanctum.Telemetry.sessions_revoked(instance, &1, :device_removed, hashes)
    )

    Enum.each(hashes, &invalidate_hash(instance, &1))
  end

  @doc """
  Drop this member's established-context memos for a session row key,
  announcing nothing.

  What a member does when it HEARS an invalidation
  (`Cyfr.StandingWatch`), and the first half of `invalidate_hash/2`. Kept
  apart from it so hearing an announcement cannot make another.
  """
  @spec drop_memo(Prima.Instance.t(), binary()) :: :ok
  def drop_memo(instance, hash) when is_binary(hash) do
    Arca.Cache.delete_match(Arca.Cache.Keys.match_established(instance, hash))
    :ok
  end

  # The memo is kept for what remains of the bound `fresh?/1` holds the
  # context to, never longer: the bound runs on this node's wall clock
  # from `validated_at`, whole milliseconds truncated, while the memo runs
  # on the monotonic clock from the put. So it is kept for the bound less
  # the time already elapsed since the validation and less one millisecond
  # for that truncation, and a context with nothing left is not memoized.
  # The elapsed time is never less than zero: a wall clock stepped back
  # since the validation shortens the memo, never keeps it past the TTL.
  # Every establish stamps `validated_at` (`validated/1`). The memo keeps
  # no door: the door is the request's, never the session's, and
  # `at_entry/2` stamps it on the hit as on the miss.
  defp memoize(key, %Context{validated_at: %DateTime{} = at} = ctx, ttl) do
    elapsed = max(DateTime.diff(now(), at, :millisecond), 0)
    left = ttl - elapsed - 1
    if left > 0, do: Arca.Cache.put(key, %{ctx | via: nil}, left), else: :ok
  end

  defp memo_key(instance, token, opts) do
    Arca.Cache.Keys.established(instance, Session.token_hash(token), Keyword.get(opts, :focus))
  end

  # A session is good at either entry of the address it was made at and
  # at no other (`Sanctum.address/2`); a request with no entry has no
  # address and stands on no session. A session made through an
  # installation is good only through that installation, on the tunnel
  # entry, and one made on another entry is good nowhere through the
  # tunnel (`Sanctum.Link.via/3`). The context takes this request's
  # entry, peer and door.
  defp at_entry(%Context{session_address: address, session_via: install} = ctx, opts) do
    via = Context.via!(Keyword.get(opts, :via))
    entry = Keyword.get(opts, :entry)
    peer = Keyword.get(opts, :peer)

    if is_binary(address) and address == Sanctum.address(ctx.instance, entry) and
         install == Sanctum.Link.via(ctx.instance, entry, peer),
       do: {:ok, %{ctx | entry: entry, peer: peer, via: via}},
       else: {:error, :unauthenticated}
  end

  defp entered(%Context{} = ctx, opts),
    do: %{ctx | entry: Keyword.get(opts, :entry), peer: Keyword.get(opts, :peer)}

  defp tenant_ok(ctx) do
    case Context.tenant_ok(ctx) do
      :ok -> :ok
      {:error, :missing_tenant} -> {:error, :no_athanor}
    end
  end

  defp focus(ctx, nil), do: {:ok, ctx}
  defp focus(ctx, coordinate), do: Context.focus(ctx, coordinate)

  # `Session.load/3` populates the namespace from the users row, but a
  # provider-synthesized Context never saw the load — refresh from the
  # row when it is missing.
  defp ensure_namespace(%Context{namespace: ns} = ctx) when is_binary(ns) and ns != "", do: ctx

  defp ensure_namespace(%Context{} = ctx),
    do: %{ctx | namespace: Sanctum.Namespace.lookup(ctx.instance, ctx.user_id)}

  # Activity-based upkeep, fire-and-forget so the hot path never waits on
  # the write: the sliding refresh, unless the caller asked for none
  # (`refresh: false`), and the session's sighting, which every use
  # records. Started only when the row the load read is due one
  # (`Session.load_sliding/3`); each write checks again.
  defp upkeep(instance, token, due, opts) do
    due = if Keyword.get(opts, :refresh, true), do: due, else: List.delete(due, :slide)
    if due != [], do: start_upkeep(instance, token, due), else: :ok
  end

  # Best effort: a pool that does not answer (the node shutting down)
  # costs the upkeep, never the establish. Its writes run past the
  # establish's caller, so its opening's close waits for them
  # (`Sanctum.Outstanding`).
  defp start_upkeep(instance, token, due) do
    logger_metadata = Prima.LoggerContext.capture()

    case Task.Supervisor.start_child(Sanctum.TaskSupervisor, fn ->
           Prima.LoggerContext.restore(logger_metadata)
           if :slide in due, do: slide(instance, token)
           if :seen in due, do: sighted(instance, token)
         end) do
      {:ok, pid} ->
        Sanctum.Outstanding.report(instance, :session_upkeep, pid)

      {:error, reason} ->
        Logger.debug("[Sanctum.Caller] session refresh task not started: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      Logger.debug(
        "[Sanctum.Caller] session refresh task not started: #{Prima.LogFilter.inspect_reason(reason)}"
      )
  end

  # The slide swallows a store that cannot answer; a connection taken away
  # under it (its owner gone) is the same unanswered read.
  defp slide(instance, token) do
    Session.refresh_if_stale(instance, token)
  catch
    :exit, reason ->
      Logger.debug(
        "[Sanctum.Caller] session refresh did not run: #{Prima.LogFilter.inspect_reason(reason)}"
      )
  end

  defp sighted(instance, token) do
    Session.seen(instance, token)
  catch
    :exit, reason ->
      Logger.debug(
        "[Sanctum.Caller] session sighting did not run: #{Prima.LogFilter.inspect_reason(reason)}"
      )
  end
end
