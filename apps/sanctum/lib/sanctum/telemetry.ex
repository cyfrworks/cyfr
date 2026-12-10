# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Telemetry do
  @moduledoc """
  Telemetry events for Sanctum.

  Every event a host consumer reads (`Cyfr.Telemetry.Catalog`) names the
  CYFR it happened in: its emitter takes the instance first and puts it
  in the metadata as `:instance`.

  ## Events

  - `[:cyfr, :sanctum, :auth]` - Authentication events
    - Measurements: `%{count: 1}`
    - Metadata: `%{provider: atom(), outcome: :success | :failure}`

  - `[:cyfr, :sanctum, :platform_context]` - Platform-scope context built
    - Measurements: `%{count: 1}`
    - Metadata: `%{user_id, auth_method, namespace, sanctioned: boolean(), caller}`

  ## Usage

  Attach a handler to receive events:

      :telemetry.attach(
        "my-handler",
        [:cyfr, :sanctum, :auth],
        &MyModule.handle_event/4,
        nil
      )

  ## Example Event Flow

      # A passkey's sign-in
      Sanctum.Telemetry.auth_event(:passkey, :success)
      # => Emits [:cyfr, :sanctum, :auth] with %{provider: :passkey, outcome: :success}

      # A refused answer
      Sanctum.Telemetry.auth_event(:unknown, :failure, %{reason: :answer_refused})
      # => Emits [:cyfr, :sanctum, :auth] with %{provider: :unknown, outcome: :failure, reason: :answer_refused}
  """

  @auth_event [:cyfr, :sanctum, :auth]
  @platform_context_event [:cyfr, :sanctum, :platform_context]

  # The standing changes this domain announces: every standing change
  # emits its event once it commits. Sanctum never broadcasts:
  # a foundation below the host emits telemetry, and the host's bridge is
  # the one place an event becomes a bus message
  # (`Cyfr.Telemetry.Catalog` lists each with its consumer).
  @notify_event [:cyfr, :sanctum, :notify]
  @caller_invalidated_event [:cyfr, :sanctum, :caller, :invalidated]
  @session_created_event [:cyfr, :sanctum, :session, :created]
  @sessions_revoked_event [:cyfr, :sanctum, :sessions, :revoked]
  @shared_thread_events %{
    changed: [:cyfr, :sanctum, :shared_thread, :changed],
    posted: [:cyfr, :sanctum, :shared_thread, :posted],
    read: [:cyfr, :sanctum, :shared_thread, :read]
  }
  @vault_entry_event [:cyfr, :sanctum, :vault, :entry_changed]
  @consent_changed_event [:cyfr, :sanctum, :consent, :changed]
  @athanor_archived_event [:cyfr, :sanctum, :athanor, :archived]
  @api_keys_event [:cyfr, :sanctum, :api_keys, :changed]
  @webhooks_event [:cyfr, :sanctum, :webhooks, :changed]
  @frame_credential_event [:cyfr, :sanctum, :frame_credential, :changed]

  # A remote identity's head as this home reads it from its directory.
  @identity_not_descendant_event [:cyfr, :sanctum, :identity, :not_descendant]
  @identity_stale_event [:cyfr, :sanctum, :identity, :stale]

  # A pending confirmation's lifecycle, one event per kind.
  @confirmation_events %{
    opened: [:cyfr, :sanctum, :confirmation, :opened],
    confirmed: [:cyfr, :sanctum, :confirmation, :confirmed],
    consumed: [:cyfr, :sanctum, :confirmation, :consumed],
    cancelled: [:cyfr, :sanctum, :confirmation, :cancelled],
    voided: [:cyfr, :sanctum, :confirmation, :voided],
    expired: [:cyfr, :sanctum, :confirmation, :expired]
  }

  # A question's life, one event per fact, from `opened` to how it
  # stopped waiting (`Sanctum.Questions`).
  @question_events %{
    opened: [:cyfr, :sanctum, :question, :opened],
    answered: [:cyfr, :sanctum, :question, :answered],
    expired: [:cyfr, :sanctum, :question, :expired],
    withdrawn: [:cyfr, :sanctum, :question, :withdrawn]
  }

  @doc """
  Emit an authentication event.

  ## Parameters

  - `provider` - The key that signed the sign-in's answer, `:passkey` or
    `:device`, or `:unknown` for an answer refused before its key was
    known (`Sanctum.SignIn`)
  - `outcome` - Result of authentication (`:success` or `:failure`)
  - `metadata` - Additional metadata map (optional)

  ## Examples

      # A sign-in
      Sanctum.Telemetry.auth_event(:passkey, :success)

      # A refused answer, with its reason
      Sanctum.Telemetry.auth_event(:unknown, :failure, %{reason: :answer_refused})
  """
  @spec auth_event(atom(), :success | :failure, map()) :: :ok
  def auth_event(provider, outcome, metadata \\ %{}) when outcome in [:success, :failure] do
    :telemetry.execute(
      @auth_event,
      %{count: 1},
      Map.merge(%{provider: provider, outcome: outcome}, metadata)
    )
  end

  @doc """
  Emit a platform-context construction event.

  Audits every platform-context construction, and nothing else: its one
  emitter is the platform-scope constructor's gate in
  `Sanctum.Context.build/1`. `metadata.sanctioned` is true for
  `Sanctum.Context.internal/1` and `Sanctum.system_context/0`; an
  unauthorized `Context.build/1` emits false before raising. A platform
  context is built for platform-scope operations. A person's platform
  capability never enters an athanor: `Sanctum.Context.focus/2` admits a
  seat alone, and a person's focus, an operator's included, builds no
  platform context and emits nothing here. An internal system context
  that works in an athanor is built for its task or narrowed by
  `Sanctum.Context.refocus/2` for `auth_method: :system`.

  Emits `[:cyfr, :sanctum, :platform_context]`.
  """
  @spec platform_context_event(map()) :: :ok
  def platform_context_event(metadata) when is_map(metadata) do
    :telemetry.execute(@platform_context_event, %{count: 1}, metadata)
  end

  @doc """
  Something happened in an athanor that its person's tray shows, or —
  with `athanor_id: nil` — something server-level its operators do.
  `kind` and `payload` are `Sanctum.Notify`'s vocabulary.
  """
  @spec notify(Prima.Instance.t(), String.t() | nil, atom(), map()) :: :ok
  def notify(instance, athanor_id, kind, payload) when is_atom(kind) and is_map(payload) do
    :telemetry.execute(@notify_event, %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      kind: kind,
      payload: payload
    })
  end

  @doc """
  The established-context memo of one session row key is no longer good.

  What travels is the session row's key — its SHA-256, which is what the
  sessions table is addressed by — and never the token itself. Every
  member drops the memos it holds for that key; the one that announced
  has already dropped its own, synchronously, before this fires.
  """
  @spec caller_invalidated(Prima.Instance.t(), binary()) :: :ok
  def caller_invalidated(instance, hash) when is_binary(hash),
    do:
      :telemetry.execute(@caller_invalidated_event, %{count: 1}, %{instance: instance, hash: hash})

  @doc "A session was minted. No token travels — a subscriber adopts its own."
  @spec session_created(Prima.Instance.t()) :: :ok
  def session_created(instance),
    do: :telemetry.execute(@session_created_event, %{count: 1}, %{instance: instance})

  @doc """
  Sessions of `user_id` were retired, every one or only some (those a
  refreshed identity head retired, `Sanctum.Caller.drop_retired/3`), for
  `reason` (`Cyfr.Bus.Session.reasons/0`), naming the retired sessions'
  row keys: whatever holds a context of theirs establishes it again and
  lets go of one that no longer stands, telling its person why when its
  own session is among them.
  """
  @spec sessions_revoked(
          Prima.Instance.t(),
          String.t(),
          :denied | :device_removed | :signed_out,
          [binary()]
        ) :: :ok
  def sessions_revoked(instance, user_id, reason, session_keys)
      when reason in [:denied, :device_removed, :signed_out] and is_list(session_keys),
      do:
        :telemetry.execute(@sessions_revoked_event, %{count: 1}, %{
          instance: instance,
          user_id: user_id,
          reason: reason,
          session_keys: session_keys
        })

  @doc """
  The shared thread `thread_id` changed (`:changed`: its title, status or
  people) or took a message (`:posted`), told to each person in
  `user_ids`: its people, and anyone a change took from it; or a person's
  own read mark in it moved (`:read`), told to that person alone.
  """
  @spec shared_thread(Prima.Instance.t(), :changed | :posted | :read, String.t(), [String.t()]) ::
          :ok
  def shared_thread(instance, kind, thread_id, user_ids)
      when is_map_key(@shared_thread_events, kind) and is_binary(thread_id) and
             is_list(user_ids) do
    :telemetry.execute(Map.fetch!(@shared_thread_events, kind), %{count: 1}, %{
      instance: instance,
      thread_id: thread_id,
      user_ids: Enum.uniq(user_ids)
    })
  end

  @doc """
  A vault entry of `athanor_id` changed. `meta` carries the entry's
  `name` for every verb — a deleted row can no longer be read for it —
  and `old_name` too on a rename, and its standing as the committed write
  left it (`Sanctum.Vault.standing/2`: `type` and `status`, both nil for
  an entry that no longer stands).
  """
  @spec vault_entry_changed(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          atom() | String.t(),
          map()
        ) :: :ok
  def vault_entry_changed(instance, athanor_id, entry_id, verb, meta) when is_map(meta) do
    :telemetry.execute(@vault_entry_event, %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      entry_id: entry_id,
      verb: verb,
      meta: meta
    })
  end

  @doc """
  The grant of the source `source_ref` in `athanor_id` moved: a
  consent revision committed (a grant or a re-consent), or a profile of it
  was revoked, after the write committed. It carries the source's
  reference and nothing of the grant.
  """
  @spec consent_changed(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def consent_changed(instance, athanor_id, source_ref)
      when is_binary(athanor_id) and is_binary(source_ref),
      do:
        :telemetry.execute(@consent_changed_event, %{count: 1}, %{
          instance: instance,
          athanor_id: athanor_id,
          source_ref: source_ref
        })

  @doc """
  An athanor was archived: whatever serves it from outside any tenant
  topic must stop. Announced after the archive's own synchronous work —
  the credentials revoked, the caller memos dropped — so nothing reads
  this as permission to keep going.
  """
  @spec athanor_archived(Prima.Instance.t(), String.t()) :: :ok
  def athanor_archived(instance, athanor_id) when is_binary(athanor_id),
    do:
      :telemetry.execute(@athanor_archived_event, %{count: 1}, %{
        instance: instance,
        athanor_id: athanor_id
      })

  @doc "The API key rows of `athanor_id` changed; readers re-read them."
  @spec api_keys_changed(Prima.Instance.t(), String.t()) :: :ok
  def api_keys_changed(instance, athanor_id) when is_binary(athanor_id),
    do:
      :telemetry.execute(@api_keys_event, %{count: 1}, %{
        instance: instance,
        athanor_id: athanor_id
      })

  @doc "The webhook rows of `athanor_id` changed; readers re-read them."
  @spec webhooks_changed(Prima.Instance.t(), String.t()) :: :ok
  def webhooks_changed(instance, athanor_id) when is_binary(athanor_id),
    do:
      :telemetry.execute(@webhooks_event, %{count: 1}, %{
        instance: instance,
        athanor_id: athanor_id
      })

  @doc """
  The frame credential `credential_id` of `user_id` was suspended or
  revoked: whatever holds an open stream under it re-establishes it at
  once rather than at its next revalidation. No bearer travels.
  """
  @spec frame_credential_changed(
          Prima.Instance.t(),
          String.t(),
          String.t(),
          :suspended | :revoked
        ) :: :ok
  def frame_credential_changed(instance, user_id, credential_id, change)
      when is_binary(user_id) and is_binary(credential_id) and change in [:suspended, :revoked] do
    :telemetry.execute(@frame_credential_event, %{count: 1}, %{
      instance: instance,
      user_id: user_id,
      credential_id: credential_id,
      change: change
    })
  end

  @doc """
  The directory `directory` served a log of `identifier` that does not
  contain the head this home verified before: the cache was left as it
  was and the head was refused. An honest directory's log only grows, so
  this is evidence about the directory, kept on the audit trail.
  """
  @spec identity_not_descendant(Prima.Instance.t(), String.t(), String.t()) :: :ok
  def identity_not_descendant(instance, identifier, directory)
      when is_binary(identifier) and is_binary(directory) do
    :telemetry.execute(@identity_not_descendant_event, %{count: 1}, %{
      instance: instance,
      identifier: identifier,
      directory: directory
    })
  end

  @doc """
  `identifier`'s head is past its freshness bound, `bound_seconds`, and
  its directory (`directory`, nil when this home has no locator for it)
  could not refresh it: that person's protected work here pauses. No
  person, token or key is named.
  """
  @spec identity_stale(Prima.Instance.t(), String.t(), String.t() | nil, pos_integer()) :: :ok
  def identity_stale(instance, identifier, directory, bound_seconds)
      when is_binary(identifier) and is_integer(bound_seconds) do
    :telemetry.execute(@identity_stale_event, %{count: 1}, %{
      instance: instance,
      identifier: identifier,
      directory: directory,
      bound_seconds: bound_seconds
    })
  end

  @typedoc "What happened to a pending confirmation."
  @type confirmation_kind :: :opened | :confirmed | :consumed | :cancelled | :voided | :expired

  @doc """
  The pending-confirmation lifecycle's announcement: the confirmation
  `ref` (`Prima.Confirmation.ref/1`) of `user_id` in `athanor_id`, for the
  operation it confirms (`tool.action`), was opened, confirmed, consumed,
  cancelled, voided or expired. Emits `[:cyfr, :sanctum, :confirmation,
  kind]` with the athanor, the person, the ref, the operation, the time
  it opened and the expiry, and nothing else: never the secret the asking
  request holds,
  the change's arguments or its preview, which a client reads under its
  own session. The host's bridge carries it to the person's own clients.
  """
  @spec confirmation(Prima.Instance.t(), confirmation_kind(), String.t(), String.t(), %{
          ref: String.t(),
          operation: String.t(),
          opened_at: DateTime.t(),
          expires_at: DateTime.t()
        }) :: :ok
  def confirmation(instance, kind, athanor_id, user_id, %{
        ref: ref,
        operation: operation,
        opened_at: %DateTime{} = opened_at,
        expires_at: %DateTime{} = expires_at
      })
      when is_map_key(@confirmation_events, kind) and is_binary(athanor_id) and
             is_binary(user_id) and is_binary(ref) and is_binary(operation) do
    :telemetry.execute(Map.fetch!(@confirmation_events, kind), %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      user_id: user_id,
      ref: ref,
      operation: operation,
      opened_at: opened_at,
      expires_at: expires_at
    })
  end

  @typedoc "What happened to a question."
  @type question_stage :: :opened | :answered | :expired | :withdrawn

  @doc """
  A question's announcement, once the write that moved it committed
  (`Sanctum.Questions`): the question `ref` of `user_id`, its recipient,
  in `athanor_id` was opened for them to answer, `open` or `left`,
  answered by them, expired with its run's deadline, or withdrawn when
  its run ended any other way. Emits `[:cyfr, :sanctum, :question, stage]`
  with the athanor, the recipient, the ref and `expires_at`, the run's
  deadline; `opened` also carries `opened_at` and `label`, the asker's
  name and the action's title or the line, which a person's attention
  lists. Never the summary or the operation, which a client reads under
  its own session. The host's bridge carries it to the recipient's own
  clients.
  """
  @spec question(Prima.Instance.t(), question_stage(), String.t(), String.t(), map()) :: :ok
  def question(instance, :opened, athanor_id, user_id, %{
        ref: ref,
        expires_at: %DateTime{} = expires_at,
        opened_at: %DateTime{} = opened_at,
        label: label
      })
      when is_binary(athanor_id) and is_binary(user_id) and is_binary(ref) and is_binary(label) do
    :telemetry.execute(@question_events.opened, %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      user_id: user_id,
      ref: ref,
      expires_at: expires_at,
      opened_at: opened_at,
      label: label
    })
  end

  def question(instance, stage, athanor_id, user_id, %{
        ref: ref,
        expires_at: %DateTime{} = expires_at
      })
      when stage in [:answered, :expired, :withdrawn] and is_binary(athanor_id) and
             is_binary(user_id) and is_binary(ref) do
    :telemetry.execute(Map.fetch!(@question_events, stage), %{count: 1}, %{
      instance: instance,
      athanor_id: athanor_id,
      user_id: user_id,
      ref: ref,
      expires_at: expires_at
    })
  end
end
