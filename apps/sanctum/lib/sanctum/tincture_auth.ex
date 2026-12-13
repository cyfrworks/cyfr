# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TinctureAuth do
  @moduledoc """
  The tincture frame protocol's two credentials: what a private tincture
  version's files are served under, and what a frame the shell opened
  presents to the endpoint. Both are narrowed derivatives of one stored
  session or API key, never credentials of their own, each under its own
  salt so neither verifies as the other. No credential of this module
  travels in a query string: a URL ends up in browser history and every
  intermediary's logs, and a `Referer` is never sent from a tincture
  (`Referrer-Policy: no-referrer`).

  A private tincture version's files are served under an **asset
  credential** in the path (`/_s/<credential>/…`, `Prima.TinctureUrl`):
  signed, opaque and URL-safe, carrying no secret, stable for one person,
  one version digest and one window under one source, and held to that
  source's rows at every fetch (`mint_asset_credential/2`,
  `verify_asset_credential/3`). The window is the platform setting
  `asset_credential_window_s`, capped by the source's remaining life. A
  canvas's page is served under the same credential, for the frame
  its path names, read under that credential's authority and held to its
  version (`page_frame/3`).

  A thread's playground page, the athanor's file
  `data/playground/<thread>/index.html` (`Prima.TinctureUrl.playground_file/1`),
  is served under a **playground credential**, an asset credential of its
  own salt naming the person, the athanor and the thread in place of a
  version digest, minted, windowed and held to its source's rows as the
  asset credential is (`mint_playground_credential/2`,
  `verify_playground_credential/3`). The shell mints it for the thread it
  shows; it opens that one file and nothing else.

  A frame the shell opens holds a **frame credential**: a bearer naming
  one row of `Arca.FrameCredentials`, which is its standing at every
  use, bound to the person, the tincture version (its reference and its
  digest) and the frame id, with a deadline of its own
  (`frame_credential_deadline_s`, capped the same way). The shell
  suspends, resumes, renews and revokes it here; a standing transition
  revokes it in its own transaction (`Arca.SecurityTransitions`); every use
  reads the row and the standing again (`mint_frame_credential/5`,
  `verify_frame_credential/3`, `suspend_frame/2`, `resume_frame/2`,
  `renew_frame/2`, `revoke_frame/2`).

  A resume and a renew rotate the bearer, never extend it: each signs a
  new bearer naming the same row, with a deadline of its own, and moves
  the row's deadline to match, so a frame hidden past its deadline, a
  canvas's included, is resumed under its source's live standing. Every
  bearer carries the deadline it was signed with and is refused past it
  whatever the row's, so a copy of an earlier bearer gains nothing from a
  renewal or a resume, and a frame no shell renews ends at its deadline.

  A frame credential may name one thread, the thread its frame draws,
  which its row keeps through every renewal and resume: the thread is read
  from the row at every use and never taken from the frame, so a frame
  reaches only the thread its row names (`Sanctum.Context`'s
  `frame_thread`). A visit's frame names instead the tincture share it
  was opened from (`shr_…`, the same argument, by its prefix), which its
  row keeps as `share_id`: the row, never an argument, is what makes a
  call a visit (`Sanctum.Context`'s `frame.share_id`).

  A candidate version's hidden trial holds a **validation credential**: a
  frame credential of the same form whose row's purpose is `validation`
  (`mint_validation_credential/4`), with a deadline of 60 seconds capped
  the same way. It is never suspended or resumed, and it is spent once,
  by the activation that names its frame and the tincture version it
  trialled, publisher, name and version with its digest
  (`consume_validation/3`).

  Minting and every use hold a credential to the rows its source names as
  they are now (`Sanctum.Caller.derived_standing/3`): a source logged out,
  deleted, expired, revoked or rotated, a person denied and allowed again,
  an athanor archived and reopened, or an athanor no longer the person's,
  refuses it for good. Only a person's session or key context mints, at
  an opening that holds its CYFR's control plane; a key with no person
  behind it mints nothing. A store that cannot answer is `{:error,
  :unavailable}`: nothing is minted and nothing served.

  Both credentials name the CYFR that minted them. Presented to another
  CYFR, one is `:invalid_credential`, expired or not, before any row is
  read, even where that CYFR's file holds rows of the same ids.
  """

  alias Sanctum.Context

  @typedoc """
  What a verified asset credential opens: the person, the athanor, the
  version digest, the shared thread whose page it serves or the share
  whose owner's release it serves (each nil but for those), the source
  binding, its expiry and the seconds it has left.
  """
  @type asset_authority :: %{
          user_id: String.t(),
          athanor_id: String.t(),
          version_digest: String.t(),
          thread: String.t() | nil,
          share: String.t() | nil,
          credential_binding: Context.credential_binding(),
          expires_at: DateTime.t(),
          remaining_s: pos_integer()
        }

  @typedoc """
  A visit's frame as a request under it names it: the visitor, their
  athanor, the share and the release digest the frame opened. The invoke
  route reads the share's owner through it (`shared_page/3`).
  """
  @type visit_authority :: %{
          user_id: String.t(),
          athanor_id: String.t(),
          share: String.t(),
          version_digest: String.t()
        }

  @typedoc """
  What a verified playground credential opens: the person, the athanor,
  the thread whose page it serves, the source binding, its expiry and the
  seconds it has left.
  """
  @type playground_authority :: %{
          user_id: String.t(),
          athanor_id: String.t(),
          thread: String.t(),
          credential_binding: Context.credential_binding(),
          expires_at: DateTime.t(),
          remaining_s: pos_integer()
        }

  @typedoc "A tincture version, as a frame credential names it."
  @type tincture_version :: %{publisher: String.t(), name: String.t(), version: String.t()}

  @typedoc """
  What a verified frame credential opens: its row's id, the frame id, the
  person, the athanor, the tincture version the frame opened and its
  digest, the frame's mode (its row's purpose), the thread and the share
  its row names, the deadline and the source binding.
  """
  @type frame_authority :: %{
          id: String.t(),
          frame_id: String.t(),
          user_id: String.t(),
          athanor_id: String.t(),
          reference: tincture_version(),
          version_digest: String.t(),
          mode: frame_mode(),
          thread: String.t() | nil,
          share: String.t() | nil,
          deadline: DateTime.t(),
          credential_binding: Context.credential_binding()
        }

  @typedoc "A frame credential's mode: a live frame's, or a validation trial's."
  @type frame_mode :: :live | :validation

  @typedoc "A frame credential's row, as `Arca.FrameCredentials` answers it."
  @type frame_row :: Arca.FrameCredentials.row()

  @typedoc "Why a credential could not be minted."
  @type mint_refusal ::
          :not_owner
          | :not_primary
          | :missing_generation
          | :not_standing
          | :not_member
          | :ip_not_allowed
          | :expired_credential
          | :identity_stale
          | :unavailable

  # The credentials of the frame protocol, each under its own salt, so
  # none verifies as another. The secret is the BEAM's, shared by every
  # CYFR it serves, so each payload names the CYFR that minted it, and a
  # verifier refuses another CYFR's before it reads a row.
  @asset_credential_salt "tincture_asset_credential_v1"
  @playground_credential_salt "tincture_playground_credential_v1"
  @frame_credential_salt "tincture_frame_credential_v1"
  @version 3

  # The frame bearer's format tag; the bearer carries the deadline it was
  # signed with.
  @frame_version 4

  # A validation credential's life, in seconds: a trial answers within
  # its own deadline, and the credential is spent at activation.
  @validation_deadline_s 60

  # The key both tincture credentials are signed with. From config, not
  # from the web endpoint's module: the auth domain must not reach into the
  # web layer for key material. In every deployed env this is the same
  # secret the endpoint signs with (runtime.exs and dev.exs set both from
  # one value), read through the domain's own key.
  defp signing_secret, do: Application.fetch_env!(:sanctum, :secret_key_base)

  # ---- minting ---------------------------------------------------------------

  # An opening that does not hold its CYFR's control plane dispenses nothing. A
  # frame credential is also written under the live slot
  # (`Arca.FrameCredentials`); an asset credential writes no row, so this
  # cached check alone stands for its ownership, a stated limit: what a
  # stale opening mints is bounded by its source session or key, whose
  # rows every fetch reads again.
  defp owner(instance),
    do: if(Arca.ControlPlane.held?(instance), do: :ok, else: {:error, :not_owner})

  # A person's session or an athanor's key, as established — never a
  # frame's context.
  defp primary(%Context{authenticated: true, auth_method: method})
       when method in [:session, :api_key],
       do: :ok

  defp primary(%Context{}), do: {:error, :not_primary}

  # The binding the mint is held to. A primary context's binding must agree
  # with the credential field its one assembly path stamped beside it
  # (`Sanctum.Session`, `Sanctum.ApiKey`) — a session's row key encoding to
  # the source id, a key's id equal to it — so a context whose method was
  # changed cannot pass a derived binding off as a primary one.
  defp claims(
         %Context{
           session_token_hash: hash,
           credential_binding: %{source_kind: :session, source_id: source_id}
         } = ctx
       )
       when is_binary(hash) and is_binary(source_id) do
    if Base.url_encode64(hash, padding: false) == source_id,
      do: bound_claims(ctx),
      else: {:error, :missing_generation}
  end

  defp claims(
         %Context{api_key_id: id, credential_binding: %{source_kind: :api_key, source_id: id}} =
           ctx
       )
       when is_binary(id),
       do: bound_claims(ctx)

  defp claims(%Context{}), do: {:error, :missing_generation}

  defp bound_claims(%Context{
         user_id: user_id,
         athanor_id: athanor_id,
         credential_binding: %{source_kind: kind, source_id: source_id} = b
       })
       when is_binary(user_id) and is_binary(athanor_id) and kind in [:session, :api_key] and
              is_binary(source_id) and is_integer(b.athanor_generation) do
    {:ok,
     %{
       user_id: user_id,
       athanor_id: athanor_id,
       user_generation: b.user_generation,
       athanor_generation: b.athanor_generation,
       source_kind: kind,
       source_id: source_id
     }}
  end

  defp bound_claims(%Context{}), do: {:error, :missing_generation}

  defp source_kind("session"), do: {:ok, :session}
  defp source_kind("api_key"), do: {:ok, :api_key}
  defp source_kind(_), do: :error

  defp positive?(n), do: is_integer(n) and n > 0

  # The binding a credential's claims name, in the context's shape.
  defp claims_binding(claims) do
    %{
      source_kind: claims.source_kind,
      source_id: claims.source_id,
      user_generation: claims.user_generation,
      athanor_generation: claims.athanor_generation
    }
  end

  # ---- the asset credential --------------------------------------------------

  @doc """
  Mint the asset credential a private tincture version's files are served
  under (`/_s/<credential>/…`, `Prima.TinctureUrl`), from a person's
  session or key context: stable for the person, the version digest and
  the window, so a browser's cache holds across page loads.

  The window is the platform setting `asset_credential_window_s`. The
  credential expires at the end of the half-window bucket after the
  current one, so what it has left is always more than half the window
  and never more than the window, and the same source minting again
  within one bucket gets the same credential; it never outlives its
  source's own expiry. A setting that cannot be read as a positive number
  of seconds is `:invalid_window`.

  Refused at an opening that does not hold its CYFR's control plane
  (`:not_owner`), for a context that is not a person's session or key
  (`:not_primary`), a context with no source binding
  (`:missing_generation`), a source that no longer stands, when the store
  cannot answer (`:unavailable`), and `:invalid_version` for a digest that
  is not one.

  `thread` names the shared thread whose page the version is (`sth_…`),
  or nil for a version of the person's own: the credential carries it
  beside the digest, and the routes that serve under it read that
  thread's copy, while the person holds a seat there and the digest is
  its page's (`Emissary.Web.CanvasController`,
  `Emissary.Web.TinctureController`). A visit's version names its share
  (`shr_…`) there instead, and the routes read the owner's release at
  the digest through the share (`shared_page/3`). `:invalid_thread` for
  anything else.
  """
  @spec mint_asset_credential(Context.t(), String.t(), String.t() | nil) ::
          {:ok, %{credential: String.t(), expires_at: DateTime.t()}}
          | {:error, mint_refusal() | :invalid_window | :invalid_version | :invalid_thread}
  def mint_asset_credential(%Context{} = ctx, version_digest, thread \\ nil) do
    with :ok <- version_digest(version_digest),
         :ok <- shared_thread(thread),
         do: mint_windowed(ctx, @asset_credential_salt, [version_digest, thread])
  end

  defp shared_thread(nil), do: :ok

  defp shared_thread(thread) do
    if Prima.UUID7.id?(thread, "sth") or Prima.UUID7.id?(thread, "shr"),
      do: :ok,
      else: {:error, :invalid_thread}
  end

  @doc """
  Mint the playground credential a thread's playground page is served
  under (`Prima.TinctureUrl.playground_path/1`), from a person's session
  or key context: it names the person, the athanor and `thread` (`daily`
  or a thread's id, `Prima.TinctureUrl.playground_thread?/1`), and so the
  one file that thread's page is. Windowed, stable within its bucket and
  capped by its source as `mint_asset_credential/2`'s is, and refused as
  it refuses; `:invalid_thread` for a thread outside that grammar.
  """
  @spec mint_playground_credential(Context.t(), String.t()) ::
          {:ok, %{credential: String.t(), expires_at: DateTime.t()}}
          | {:error, mint_refusal() | :invalid_window | :invalid_thread}
  def mint_playground_credential(%Context{} = ctx, thread) do
    if Prima.TinctureUrl.playground_thread?(thread),
      do: mint_windowed(ctx, @playground_credential_salt, thread),
      else: {:error, :invalid_thread}
  end

  # An asset credential or a playground credential: `subject` is the
  # version digest and its shared thread, or the thread a playground
  # opens, under the salt of its kind.
  defp mint_windowed(ctx, salt, subject) do
    with :ok <- owner(ctx.instance),
         :ok <- primary(ctx),
         {:ok, window} <- setting(ctx.instance, "asset_credential_window_s", :invalid_window),
         {:ok, claims} <- claims(ctx),
         {:ok, %{now: now, source_expires_at: source}} <-
           Sanctum.Caller.derived_standing(ctx.instance, claims,
             client_ip: ctx.client_ip,
             entry: ctx.entry
           ) do
      {start, expires} = asset_expiry(DateTime.to_unix(now), window, source)

      if expires > DateTime.to_unix(now) do
        payload = asset_payload(ctx.instance, claims, subject, expires)

        credential =
          Plug.Crypto.sign(signing_secret(), salt, payload,
            signed_at: start,
            max_age: expires - start
          )

        {:ok, %{credential: credential, expires_at: DateTime.from_unix!(expires)}}
      else
        {:error, :expired_credential}
      end
    end
  end

  @doc """
  What an asset credential opens, held to the rows it names as they are
  now: the person, the athanor, the version digest, the source binding and
  the seconds it has left, which a response's `Cache-Control: max-age`
  never exceeds. `client_ip:` is the request's address, for a key's
  allowlist, and `entry:` the listener it came in by: a credential minted
  under a session at one address opens nothing at the other.

  Refused with `:invalid_credential` for anything this server did not
  sign as an asset credential of `instance`'s CYFR, expired or not,
  `:expired_credential` for one of its own past its window, and as
  `Sanctum.Caller.derived_standing/3` refuses when its source was
  retired or its person or athanor changed standing since: a retirement
  refuses every later fetch. A remote person's session source pauses it
  as `:identity_stale` while their identity cannot be confirmed fresh.
  """
  @spec verify_asset_credential(Prima.Instance.t(), String.t(), keyword()) ::
          {:ok, asset_authority()}
          | {:error,
             :invalid_credential
             | :expired_credential
             | :not_standing
             | :not_member
             | :ip_not_allowed
             | :identity_stale
             | :unavailable}
  def verify_asset_credential(%Prima.Instance{} = instance, credential, opts \\ [])
      when is_binary(credential) and is_list(opts) do
    case verify_windowed(instance, @asset_credential_salt, credential, opts) do
      {:ok, opened, [digest, bound]}
      when is_binary(digest) and digest != "" and
             (is_nil(bound) or (is_binary(bound) and bound != "")) ->
        {thread, share} = thread_or_share(bound)
        {:ok, Map.merge(opened, %{version_digest: digest, thread: thread, share: share})}

      {:ok, _opened, _another_subject} ->
        {:error, :invalid_credential}

      {:error, _} = refused ->
        refused
    end
  end

  @doc """
  What a playground credential opens, held to the rows it names as they
  are now, as `verify_asset_credential/3` holds an asset credential: the
  person, the athanor, the thread, the source binding and the seconds it
  has left. Refused as that function refuses; an asset credential, a
  frame credential or another CYFR's playground credential is
  `:invalid_credential`.
  """
  @spec verify_playground_credential(Prima.Instance.t(), String.t(), keyword()) ::
          {:ok, playground_authority()}
          | {:error,
             :invalid_credential
             | :expired_credential
             | :not_standing
             | :not_member
             | :ip_not_allowed
             | :identity_stale
             | :unavailable}
  def verify_playground_credential(%Prima.Instance{} = instance, credential, opts \\ [])
      when is_binary(credential) and is_list(opts) do
    with {:ok, opened, thread} <-
           verify_windowed(instance, @playground_credential_salt, credential, opts) do
      if is_binary(thread) and Prima.TinctureUrl.playground_thread?(thread),
        do: {:ok, Map.put(opened, :thread, thread)},
        else: {:error, :invalid_credential}
    end
  end

  defp verify_windowed(instance, salt, credential, opts) do
    with {:ok, claims, subject, expires} <- asset_claims(instance, salt, credential),
         {:ok, %{now: now}} <-
           Sanctum.Caller.derived_standing(instance, claims,
             client_ip: Keyword.get(opts, :client_ip),
             entry: Keyword.get(opts, :entry)
           ) do
      remaining = expires - DateTime.to_unix(now)

      if remaining > 0 do
        {:ok,
         %{
           user_id: claims.user_id,
           athanor_id: claims.athanor_id,
           credential_binding: claims_binding(claims),
           expires_at: DateTime.from_unix!(expires),
           remaining_s: remaining
         }, subject}
      else
        {:error, :expired_credential}
      end
    end
  end

  # The bucket the credential's expiry falls in: half the window wide, so
  # every mint within one bucket answers the same credential and each has
  # more than half the window left. A one-second window has no half; its
  # credential is the second's. Capped by the source's own expiry, floored
  # to the second so the signed deadline never outlives it.
  defp asset_expiry(now, 1, source), do: cap({now, now + 1}, source)

  defp asset_expiry(now, window, source) do
    half = div(window, 2)
    start = div(now, half) * half
    cap({start, start + 2 * half}, source)
  end

  defp cap({start, expires}, nil), do: {start, expires}

  defp cap({start, expires}, %DateTime{} = source),
    do: {start, min(expires, DateTime.to_unix(source))}

  # A positive number of seconds from the platform settings: anything else
  # — no value, zero, a store that was never installed — is `absent`, and
  # a store that cannot answer is `:unavailable`.
  defp setting(instance, key, absent) do
    case Arca.PlatformSettings.effective(instance, key) do
      {:ok, seconds} when is_integer(seconds) and seconds > 0 -> {:ok, seconds}
      {:error, :unavailable} -> {:error, :unavailable}
      _absent -> {:error, absent}
    end
  end

  defp version_digest("sha256:" <> hex = digest) when byte_size(hex) == 64 do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, hex), do: :ok, else: invalid_version(digest)
  end

  defp version_digest(digest), do: invalid_version(digest)

  defp invalid_version(_digest), do: {:error, :invalid_version}

  # A list, never a map: its encoding is the same bytes for the same
  # fields, which is what keeps a credential stable within its bucket.
  defp asset_payload(%Prima.Instance{id: instance_id}, claims, subject, expires) do
    [
      @version,
      instance_id,
      claims.user_id,
      claims.athanor_id,
      subject,
      Atom.to_string(claims.source_kind),
      claims.source_id,
      claims.user_generation,
      claims.athanor_generation,
      expires
    ]
  end

  # The signature is checked with no age limit, so a credential of another
  # CYFR, of another format or of no signature answers alike, expired or
  # not; only this CYFR's own is then judged by its age: its signed
  # `expires`, the second it was signed to live until.
  defp asset_claims(%Prima.Instance{id: instance_id}, salt, credential) do
    case Plug.Crypto.verify(signing_secret(), salt, credential, max_age: :infinity) do
      {:ok,
       [
         @version,
         ^instance_id,
         user_id,
         athanor_id,
         subject,
         kind,
         source_id,
         user_gen,
         ath_gen,
         expires
       ]} ->
        with {:ok, source_kind} <- source_kind(kind),
             true <-
               Enum.all?([user_id, athanor_id, source_id], &(is_binary(&1) and &1 != "")),
             true <- positive?(user_gen) and positive?(ath_gen) and is_integer(expires),
             :ok <- unexpired(expires * 1_000) do
          {:ok,
           %{
             user_id: user_id,
             athanor_id: athanor_id,
             user_generation: user_gen,
             athanor_generation: ath_gen,
             source_kind: source_kind,
             source_id: source_id
           }, subject, expires}
        else
          {:error, :expired_credential} -> {:error, :expired_credential}
          _ -> {:error, :invalid_credential}
        end

      _other_or_unsigned ->
        {:error, :invalid_credential}
    end
  end

  # ---- the frame credential --------------------------------------------------

  @doc """
  Mint the credential of one frame the shell opened, from a person's
  session or key context: a bearer the frame presents on every request
  (`Prima.TinctureWire`), whose row (`Arca.FrameCredentials`) is its
  standing at every use. It binds the person, the tincture version the
  frame opened — `reference`, its `publisher`, `name` and `version` — and
  that version's release digest and the frame id, and `thread`, the
  thread the frame draws (a thread's id or `daily`), or nil
  for a frame of no thread. The row keeps the thread, and every renewal
  and resume of it reads the thread back from the row. A share's id
  (`shr_…`) there names the tincture share a visit's frame was opened
  from instead, which the row keeps as its `share_id`, its thread none.

  Its deadline is the platform setting `frame_credential_deadline_s` from
  now, capped by the source's own expiry. A frame id that is not one is
  `:missing_frame_id`; a setting that cannot be read as a positive number
  of seconds is `:missing_deadline`. Otherwise refused as
  `mint_asset_credential/2` refuses, `:invalid_reference` for a reference
  that does not name a tincture version, `:invalid_version` for a digest
  that is not one, `:conflict` for a frame id the athanor already
  holds, and `:not_found` for a shared thread's frame whose seat, open
  thread or page no longer stands when it is minted, and for a visit's
  frame whose share no longer admits the person.

  Answers the bearer, the row's id — which `suspend_frame/2`,
  `resume_frame/2` and `revoke_frame/2` name — and the deadline.
  """
  @spec mint_frame_credential(
          Context.t(),
          tincture_version(),
          String.t(),
          String.t(),
          String.t() | nil
        ) ::
          {:ok, %{credential: String.t(), id: String.t(), deadline: DateTime.t()}}
          | {:error,
             mint_refusal()
             | :missing_frame_id
             | :missing_deadline
             | :invalid_reference
             | :invalid_version
             | :conflict
             | :not_found}
  def mint_frame_credential(%Context{} = ctx, reference, version_digest, frame_id, thread \\ nil)
      when is_nil(thread) or (is_binary(thread) and thread != ""),
      do: mint_frame(ctx, reference, version_digest, frame_id, :live, thread)

  @doc """
  Mint the validation credential of one hidden frame a candidate tincture
  version is trialled in: `mint_frame_credential/5`'s arguments but the
  thread, since a trial draws no thread, its checks and refusals, and a
  bearer of the same form, whose row's purpose is
  `validation` — the established frame's mode says so (`Sanctum.Context`'s
  `frame.mode`). Its deadline is 60 seconds from now, never past the
  source's own expiry, and not the `frame_credential_deadline_s` setting.

  It is never suspended or resumed (`suspend_frame/2` and `resume_frame/2`
  answer `:validation`); `revoke_frame/2` discards it, and
  `consume_validation/3` spends it.
  """
  @spec mint_validation_credential(Context.t(), tincture_version(), String.t(), String.t()) ::
          {:ok, %{credential: String.t(), id: String.t(), deadline: DateTime.t()}}
          | {:error,
             mint_refusal()
             | :missing_frame_id
             | :invalid_reference
             | :invalid_version
             | :conflict}
  def mint_validation_credential(%Context{} = ctx, reference, version_digest, frame_id),
    do: mint_frame(ctx, reference, version_digest, frame_id, :validation, nil)

  defp mint_frame(ctx, reference, version_digest, frame_id, mode, bound) do
    {thread, share} = thread_or_share(bound)

    with :ok <- owner(ctx.instance),
         :ok <- primary(ctx),
         :ok <- frame_id(frame_id),
         :ok <- tincture_version(reference),
         :ok <- version_digest(version_digest),
         {:ok, lifetime} <- frame_lifetime(ctx.instance, mode),
         {:ok, claims} <- claims(ctx),
         {:ok, %{now: now, source_expires_at: source}} <-
           Sanctum.Caller.derived_standing(ctx.instance, claims,
             client_ip: ctx.client_ip,
             entry: ctx.entry
           ),
         {:ok, deadline} <- frame_deadline(now, lifetime, source),
         {:ok, row} <-
           stored(
             Arca.FrameCredentials.mint(Context.actor(ctx), %{
               user_id: claims.user_id,
               publisher: reference.publisher,
               name: reference.name,
               version: reference.version,
               version_digest: version_digest,
               frame_id: frame_id,
               source_kind: Atom.to_string(claims.source_kind),
               source_id: claims.source_id,
               purpose: Atom.to_string(mode),
               thread: thread,
               share_id: share,
               deadline: deadline
             })
           ) do
      {:ok, signed(ctx.instance, row, claims, now)}
    end
  end

  # A bearer naming `row`, signed for the row's deadline. The row is the
  # standing, and the bearer only names it: the generations it carries are
  # the ones the caller just read, and a use whose
  # rows no longer carry them is refused whether or not the transition that
  # moved them reached this row first. It carries the deadline it was
  # signed with, which no later move of the row's lengthens.
  defp signed(%Prima.Instance{id: instance_id}, row, claims, now) do
    bearer =
      Plug.Crypto.sign(
        signing_secret(),
        @frame_credential_salt,
        [
          @frame_version,
          instance_id,
          row.id,
          claims.athanor_id,
          claims.user_generation,
          claims.athanor_generation,
          DateTime.to_unix(row.deadline, :microsecond)
        ],
        signed_at: DateTime.to_unix(now),
        max_age: max(DateTime.diff(row.deadline, now, :second), 1)
      )

    %{credential: bearer, id: row.id, deadline: row.deadline}
  end

  @doc """
  What a frame credential opens, held to its row and to the rows its
  source's standing rests on, read from the store at every use and never
  from a memo: so no use outlives the session-freshness bound
  (`Sanctum.Caller.fresh?/1`). `client_ip:` is the request's address, for
  a key's allowlist, and `entry:` the listener it came in by: a credential
  minted under a session at one address opens nothing at the other.

  `held: true` reads it for a stream it already opened, which is held to
  the row: the bearer's own signed deadline and age end nothing, and the
  deadline answered is the row's, which a renewal or a resume moves. So a
  renewal keeps every open stream of the frame, and its suspension,
  revocation or the row's deadline ends each of them. A request is never
  read this way: a bearer a renewal replaced opens nothing past its own
  deadline.

  Answers the frame's authority — the person, the athanor, the tincture
  version (`reference`) and its digest, the frame id,
  the row's id, its mode (`:live` or `:validation`), the thread its row
  is bound to (nil for none), the share a visit's row names (nil for
  none), its deadline (the
  row's, or the bearer's own when that is earlier: a bearer a renewal
  replaced keeps the deadline it was signed with) and the source binding
  — or `:invalid_credential` for a bearer this server did not sign as one
  of `instance`'s CYFR, expired or not, `:suspended`, `:revoked`,
  `:expired_credential` past either deadline,
  and a source's or a standing's refusal (`:not_standing`, `:not_member`,
  `:ip_not_allowed`, and `:identity_stale` while a remote person's session
  source cannot have their identity confirmed fresh); `:unavailable` when
  the store cannot answer.
  """
  @spec verify_frame_credential(Prima.Instance.t(), String.t(), keyword()) ::
          {:ok, frame_authority()}
          | {:error,
             :invalid_credential
             | :suspended
             | :revoked
             | :expired_credential
             | :not_standing
             | :not_member
             | :ip_not_allowed
             | :identity_stale
             | :unavailable}
  def verify_frame_credential(%Prima.Instance{} = instance, bearer, opts \\ [])
      when is_binary(bearer) and is_list(opts) do
    held? = Keyword.get(opts, :held, false)

    with {:ok, id, athanor_id, bound} <- frame_bearer(instance, bearer, held?),
         {:ok, row} <- frame_row(instance, athanor_id, id),
         :ok <- frame_state(row),
         claims = frame_claims(row, bound),
         {:ok, %{now: now}} <-
           Sanctum.Caller.derived_standing(instance, claims,
             client_ip: Keyword.get(opts, :client_ip),
             entry: Keyword.get(opts, :entry)
           ) do
      deadline =
        if held?, do: row.deadline, else: Enum.min([row.deadline, bound.deadline], DateTime)

      if DateTime.compare(deadline, now) == :gt do
        {:ok,
         %{
           id: row.id,
           frame_id: row.frame_id,
           user_id: row.user_id,
           athanor_id: row.athanor_id,
           reference: %{publisher: row.publisher, name: row.name, version: row.version},
           version_digest: row.version_digest,
           mode: frame_mode(row.purpose),
           thread: row.thread,
           share: row.share_id,
           deadline: deadline,
           credential_binding: claims_binding(claims)
         }}
      else
        {:error, :expired_credential}
      end
    end
  end

  @doc """
  Suspend the frame credential `id` of the context's person: its bearer
  opens nothing until `resume_frame/2`. `:not_found` for a row that is
  not the person's in the context's athanor; `:revoked` for one revoked;
  `:validation` for a validation credential, which is never suspended and
  stays as it is. A suspension is announced once it is stored
  (`Sanctum.Telemetry.frame_credential_changed/4`).
  """
  @spec suspend_frame(Context.t(), String.t()) ::
          {:ok, frame_row()}
          | {:error, :not_found | :revoked | :validation | :no_athanor | :unavailable}
  def suspend_frame(%Context{} = ctx, id) when is_binary(id) do
    with {:ok, _row} <- own_frame(ctx, id),
         {:ok, row} <- stored(Arca.FrameCredentials.suspend(Context.actor(ctx), id)) do
      announced(ctx.instance, row, :suspended)
    end
  end

  @doc """
  Resume the suspended frame credential `id` of the context's person, at
  an opening that owns its slot and while the context's own source still
  stands, and rotate its bearer: the standing is derived again as a mint
  derives it, and the answer is a new bearer naming the same row, with a
  new deadline (`frame_credential_deadline_s` from now, capped by the
  source's own expiry) that the row takes as it resumes. A row whose
  deadline passed while it was suspended is resumed all the same: every
  bearer signed for it before is refused past its own deadline, so only
  this one opens it. An active row before its deadline keeps its deadline,
  and the answer is a new bearer for it.

  `:expired` for an active row past its deadline, `:revoked` for one
  revoked, `:validation` for a validation credential, which is never
  resumed, `:not_found` for a row not the person's or not minted under
  the context's own source, `:not_owner` at an opening that lost its slot,
  and the standing's refusals as `mint_frame_credential/5` answers them;
  none of them writes anything.
  """
  @spec resume_frame(Context.t(), String.t()) ::
          {:ok, %{credential: String.t(), id: String.t(), deadline: DateTime.t()}}
          | {:error,
             mint_refusal()
             | :missing_deadline
             | :not_found
             | :revoked
             | :expired
             | :validation
             | :no_athanor}
  def resume_frame(%Context{} = ctx, id) when is_binary(id),
    do: rotate(ctx, id, &Arca.FrameCredentials.resume/3)

  @doc """
  Renew the active frame credential `id` of the context's person while
  its frame runs: `resume_frame/2`'s rotation for a row that stays active.
  The standing is derived again as a mint derives it; the row's deadline
  becomes `frame_credential_deadline_s` from now, capped by the source's
  own expiry, written under the opening's ownership; and the answer is a
  new bearer naming the same row, bound to the row's own version digest.
  The bearer it replaces keeps its own deadline.

  `:suspended` for a suspended row, `:revoked` for one revoked,
  `:validation` for a validation credential, `:expired` for one past its
  deadline, `:not_found` for a row not the person's or not minted under
  the context's own source, `:not_owner` at an opening that lost its slot,
  and the standing's refusals as `mint_frame_credential/5` answers them;
  none of them writes anything.
  """
  @spec renew_frame(Context.t(), String.t()) ::
          {:ok, %{credential: String.t(), id: String.t(), deadline: DateTime.t()}}
          | {:error,
             mint_refusal()
             | :missing_deadline
             | :not_found
             | :suspended
             | :revoked
             | :expired
             | :validation
             | :no_athanor}
  def renew_frame(%Context{} = ctx, id) when is_binary(id),
    do: rotate(ctx, id, &Arca.FrameCredentials.renew/3)

  # One rotation: the standing a mint reads, the person's own row minted
  # under this source, the new deadline written by `write` under the row's
  # lock and the opening's slot, and a bearer signed for it.
  defp rotate(ctx, id, write) do
    with :ok <- owner(ctx.instance),
         :ok <- primary(ctx),
         {:ok, lifetime} <- frame_lifetime(ctx.instance, :live),
         {:ok, _row, claims, %{now: now, source_expires_at: source}} <- standing_frame(ctx, id),
         {:ok, deadline} <- frame_deadline(now, lifetime, source),
         {:ok, row} <- stored(write.(Context.actor(ctx), id, deadline)) do
      {:ok, signed(ctx.instance, row, claims, now)}
    end
  end

  # The person's own row `id`, minted under the context's own source, while
  # that source stands as a mint derives it: what a renewal signs for and a
  # frame's binding is read from.
  defp standing_frame(ctx, id) do
    with {:ok, claims} <- claims(ctx),
         {:ok, standing} <-
           Sanctum.Caller.derived_standing(ctx.instance, claims,
             client_ip: ctx.client_ip,
             entry: ctx.entry
           ),
         {:ok, row} <- own_frame(ctx, id),
         :ok <- same_source(row, claims),
         do: {:ok, row, claims, standing}
  end

  # A bearer is signed only with the standing of the source its row was
  # minted under.
  defp same_source(%{source_kind: kind, source_id: source_id}, claims) do
    if kind == Atom.to_string(claims.source_kind) and source_id == claims.source_id,
      do: :ok,
      else: {:error, :not_found}
  end

  @doc """
  Revoke the frame credential `id` of the context's person, as the shell
  discards its frame. Revoking a revoked row answers it as it is; an
  opening that lost its slot may still revoke. A revocation is announced
  once it is stored (`Sanctum.Telemetry.frame_credential_changed/4`).
  """
  @spec revoke_frame(Context.t(), String.t()) ::
          {:ok, frame_row()} | {:error, :not_found | :no_athanor | :unavailable}
  def revoke_frame(%Context{} = ctx, id) when is_binary(id) do
    with {:ok, _row} <- own_frame(ctx, id),
         {:ok, row} <- stored(Arca.FrameCredentials.revoke(Context.actor(ctx), id)) do
      announced(ctx.instance, row, :revoked)
    end
  end

  @doc """
  The binding of the context's person's live frame credential `id`: the
  thread its row names (nil for none), the share a visit's row names (nil
  for none), the pinned reference of its
  tincture, and the release digest it was minted under, read from the
  row in the context's athanor at every call, so
  a call made for the frame never takes either from the frame. The row is
  held as a renewal holds it: minted under the context's own source, which
  still stands. `:not_found` for a row that is not the person's there or
  not minted under the context's source, `:suspended`, `:revoked`,
  `:expired_credential` past the row's deadline, `:validation` for a
  validation credential, which makes no call for a person, and the
  standing's refusals as `mint_frame_credential/5` answers them.
  """
  @spec frame_binding(Context.t(), String.t()) ::
          {:ok,
           %{
             thread: String.t() | nil,
             share: String.t() | nil,
             reference: Context.frame_ref(),
             version_digest: String.t()
           }}
          | {:error,
             mint_refusal()
             | :not_found
             | :suspended
             | :revoked
             | :expired_credential
             | :validation
             | :no_athanor
             | :unavailable}
  def frame_binding(%Context{} = ctx, id) when is_binary(id) do
    with {:ok, row, _claims, %{now: now}} <- standing_frame(ctx, id),
         :ok <- frame_state(row),
         :live <- frame_mode(row.purpose) do
      if DateTime.compare(row.deadline, now) == :gt,
        do:
          {:ok,
           %{
             thread: row.thread,
             share: row.share_id,
             reference: %{publisher: row.publisher, name: row.name, version: row.version},
             version_digest: row.version_digest
           }},
        else: {:error, :expired_credential}
    else
      :validation -> {:error, :validation}
      {:error, _} = refusal -> refusal
    end
  end

  # A suspension or a revocation is a standing change, announced once it
  # is stored, so a stream held open under the credential is
  # re-established at once.
  defp announced(instance, row, change) do
    Sanctum.Telemetry.frame_credential_changed(instance, row.user_id, row.id, change)
    {:ok, row}
  end

  @doc """
  Spend the validation credential of the frame `frame_id`, once, for the
  context's person: at an opening that owns its slot, from a person's
  session or key context, and only while the credential is a validation
  credential of the person's, standing and unexpired, and was minted for
  `trialled`, the tincture version the activation names, its publisher,
  name and version with its digest (`Arca.FrameCredentials.consume/3`).
  What is checked is checked before anything is written, in one
  transaction.

  `:ok` once it is spent. `:not_validated` for a frame with no such
  credential, another publisher's version of the same name and digest
  included, which spends nothing, so the version it was minted for then
  still succeeds. `:not_owner` at an opening that lost its slot,
  `:not_primary` for a context that is not a person's session or key,
  `:no_athanor` for one with no athanor, and `:unavailable` when the store
  cannot answer; none spends anything.
  """
  @spec consume_validation(
          Context.t(),
          String.t(),
          %{reference: tincture_version(), version_digest: String.t()}
        ) ::
          :ok
          | {:error, :not_validated | :not_owner | :not_primary | :no_athanor | :unavailable}
  def consume_validation(
        %Context{} = ctx,
        frame_id,
        %{reference: %{}, version_digest: digest} = trialled
      )
      when is_binary(frame_id) and is_binary(digest) do
    with :ok <- owner(ctx.instance),
         :ok <- primary(ctx) do
      case stored(Arca.FrameCredentials.consume(Context.actor(ctx), frame_id, trialled)) do
        {:ok, _row} -> :ok
        {:error, :not_live} -> {:error, :not_validated}
        {:error, _reason} = refusal -> refusal
      end
    end
  end

  @doc """
  The frame `frame_id` a canvas's page names, read under the
  authority of the page's asset credential (`verify_asset_credential/3`):
  the row of that frame id in the authority's athanor, of the authority's
  person. It answers the tincture version the frame opened and its digest
  only while the row stands, active or suspended with its deadline after
  the store's clock, and only for a row minted for the version the asset
  credential opens, and bound to the shared thread it names, if any, so
  a page is served for its own open alone.

  Every other row, and no row, is `:not_found`; a store that cannot
  answer is `:unavailable`. Nothing is written.
  """
  @spec page_frame(Prima.Instance.t(), asset_authority(), String.t()) ::
          {:ok, %{reference: tincture_version(), version_digest: String.t()}}
          | {:error, :not_found | :unavailable}
  def page_frame(
        instance,
        %{user_id: user_id, athanor_id: athanor_id, version_digest: digest} = authority,
        frame_id
      )
      when is_binary(user_id) and user_id != "" and is_binary(athanor_id) and athanor_id != "" and
             is_binary(digest) and is_binary(frame_id) do
    actor =
      Context.build(
        instance: instance,
        user_id: user_id,
        athanor_id: athanor_id,
        scope: :athanor,
        via: :system
      )
      |> Context.actor()

    with {:ok, row} <- stored(Arca.FrameCredentials.get_by_frame_id(actor, frame_id)),
         {:ok, now} <- store_clock() do
      if standing_page_frame?(row, digest, now) and page_thread?(row, authority),
        do:
          {:ok,
           %{
             reference: %{publisher: row.publisher, name: row.name, version: row.version},
             version_digest: row.version_digest
           }},
        else: {:error, :not_found}
    else
      {:error, :unavailable} -> {:error, :unavailable}
      {:error, _absent} -> {:error, :not_found}
    end
  end

  def page_frame(_instance, _authority, _frame_id), do: {:error, :not_found}

  defp standing_page_frame?(
         %{state: state, version_digest: digest, deadline: deadline},
         digest,
         now
       )
       when state in ["active", "suspended"],
       do: DateTime.compare(deadline, now) == :gt

  defp standing_page_frame?(_row, _digest, _now), do: false

  @doc """
  The page of the shared thread a verified asset credential names
  (`verify_asset_credential/3`), for every route that serves under one:
  answered only while the credential's person holds a seat in the thread
  now and the credential's digest is the thread's page now, and only for
  the version `wanted` names (`[publisher, name, version]`, nil for the
  page's own), read from the thread's copy
  (`Sanctum.SharedThreads.page/3`), whatever the person installed.
  Answers the context the copy is read under, and the copy's segments,
  manifest and reference. A seat or a digest that fails is `:not_found`,
  as no thread is, so neither says which check failed; a store that could
  not say is `:unavailable`.

  The copy lies in the server's global storage, which the system actor
  alone opens, so it is read under the server's own context
  (`Sanctum.Context.internal/2`), at the segments the thread's row names
  and nothing else of the path.

  A credential that names a share instead reads the share's tincture in
  its owner's athanor at the version `wanted` names, only while the share
  admits the person now and that version's release digest is the
  credential's (`Sanctum.TinctureAccess.get_shared/3`, at that pin):
  never the person's own registry nor the owner's newest. It answers the
  owner's context, which the files are read under, and the release's
  segments, manifest and reference; a share not offered now, a tincture
  of another name and a moved release are each `:not_found`. A visit's
  frame (`visit_authority/0`) is read as such a credential is.
  """
  @spec shared_page(
          Prima.Instance.t(),
          asset_authority() | visit_authority(),
          [String.t()] | nil
        ) ::
          {:ok, Context.t(),
           %{segments: [String.t()], manifest: map(), reference: tincture_version()}}
          | {:error, :not_found | :unavailable}
  def shared_page(
        %Prima.Instance{} = instance,
        %{user_id: user_id, thread: thread, version_digest: digest},
        wanted
      )
      when is_binary(thread) do
    case Sanctum.SharedThreads.page(instance, user_id, thread) do
      {:ok, %{version_digest: ^digest, reference: reference} = page} ->
        if is_nil(wanted) or wanted == [reference.publisher, reference.name, reference.version],
          do:
            {:ok, Context.internal(instance, via: :system),
             %{segments: page.segments, manifest: page.manifest, reference: reference}},
          else: {:error, :not_found}

      {:error, {:unavailable, _}} ->
        {:error, :unavailable}

      _not_seated_or_another_page ->
        {:error, :not_found}
    end
  end

  def shared_page(
        %Prima.Instance{} = instance,
        %{user_id: user_id, athanor_id: athanor_id, share: share, version_digest: digest},
        [publisher, name, version]
      )
      when is_binary(share) and is_binary(user_id) and user_id != "" and is_binary(digest) do
    # The person the credential names, as the share's offer reads them
    # (`Sanctum.Shares.visit/2`), whose standing was read with the
    # credential: the server's own read for them, which holds no
    # permission and runs nothing.
    visitor =
      Context.internal(instance,
        via: :system,
        user_id: user_id,
        athanor_id: athanor_id,
        scope: :athanor,
        permissions: []
      )

    case Sanctum.TinctureAccess.get_shared(visitor, share, %{
           version: version,
           version_digest: digest
         }) do
      {:ok, %{tincture: %{publisher: ^publisher, name: ^name} = tincture, owner: owner}} ->
        {:ok, owner,
         %{
           segments: tincture.segments,
           manifest: tincture.manifest,
           reference: %{publisher: publisher, name: name, version: tincture.version}
         }}

      {:error, :unavailable} ->
        {:error, :unavailable}

      _not_offered_another_tincture_or_moved ->
        {:error, :not_found}
    end
  end

  def shared_page(%Prima.Instance{}, %{share: share}, _wanted) when is_binary(share),
    do: {:error, :not_found}

  def shared_page(_instance, _authority, _wanted), do: {:error, :not_found}

  # A shared thread's page is served for a frame bound to that thread
  # alone, and a frame bound to a shared thread is served that thread's
  # page alone: a credential of a version of the person's own names no
  # shared thread, and serves no frame of one.
  defp page_thread?(%{thread: thread}, %{thread: thread}) when is_binary(thread), do: true
  defp page_thread?(_row, %{thread: shared}) when is_binary(shared), do: false
  defp page_thread?(%{share_id: share}, %{share: share}) when is_binary(share), do: true
  defp page_thread?(_row, %{share: share}) when is_binary(share), do: false
  defp page_thread?(%{share_id: share}, _own) when is_binary(share), do: false
  defp page_thread?(%{thread: "sth_" <> _}, _own), do: false
  defp page_thread?(_row, _authority), do: true

  # The thread or the share a credential's one argument names, by its
  # prefix: a share's id (`shr_…`) names the share, anything else the
  # thread.
  defp thread_or_share(bound) when is_binary(bound) do
    if Prima.UUID7.id?(bound, "shr"), do: {nil, bound}, else: {bound, nil}
  end

  defp thread_or_share(nil), do: {nil, nil}

  # The database's clock, which judges every frame credential's deadline.
  defp store_clock do
    {:ok, Arca.ServerMetaStorage.now!()}
  rescue
    _unreadable -> {:error, :unavailable}
  end

  defp frame_id(id),
    do: if(Prima.TinctureWire.frame_id?(id), do: :ok, else: {:error, :missing_frame_id})

  # A tincture version by its publisher, name and exact version.
  defp tincture_version(%{publisher: publisher, name: name, version: version})
       when is_binary(publisher) and is_binary(name) and is_binary(version) do
    with :ok <- Prima.EntryRef.validate_ref_parts(publisher, name),
         :ok <- Prima.EntryRef.validate_version(version) do
      :ok
    else
      _ -> {:error, :invalid_reference}
    end
  end

  defp tincture_version(_reference), do: {:error, :invalid_reference}

  # How long a frame credential lives before its source caps it: the
  # setting for a live frame, the module's own constant for a validation
  # trial.
  defp frame_lifetime(instance, :live),
    do: setting(instance, "frame_credential_deadline_s", :missing_deadline)

  defp frame_lifetime(_instance, :validation), do: {:ok, @validation_deadline_s}

  # A frame's mode, from its row's purpose, which the store holds to
  # these two.
  defp frame_mode("live"), do: :live
  defp frame_mode("validation"), do: :validation

  defp frame_deadline(now, lifetime, source) do
    deadline =
      [DateTime.add(now, lifetime, :second), source]
      |> Enum.reject(&is_nil/1)
      |> Enum.min(DateTime)

    if DateTime.compare(deadline, now) == :gt,
      do: {:ok, deadline},
      else: {:error, :expired_credential}
  end

  # The signature is checked with no age limit, so a bearer of another
  # CYFR, of another format or of no signature answers alike, expired or
  # not; only this CYFR's own is then judged by its age: the deadline it
  # was signed with. A held stream's bearer is read for the row it names
  # whatever its own age: the stream is held to the row, so the bearer's
  # signed deadline is not what ends it.
  defp frame_bearer(%Prima.Instance{id: instance_id}, bearer, held?) do
    case Plug.Crypto.verify(signing_secret(), @frame_credential_salt, bearer, max_age: :infinity) do
      {:ok, [@frame_version, ^instance_id, id, athanor_id, user_gen, ath_gen, deadline]}
      when is_binary(id) and id != "" and is_binary(athanor_id) and athanor_id != "" and
             is_integer(deadline) ->
        with true <- positive?(user_gen) and positive?(ath_gen),
             :ok <- if(held?, do: :ok, else: unexpired(div(deadline, 1_000))) do
          {:ok, id, athanor_id,
           %{
             user_generation: user_gen,
             athanor_generation: ath_gen,
             deadline: DateTime.from_unix!(deadline, :microsecond)
           }}
        else
          {:error, :expired_credential} -> {:error, :expired_credential}
          _ -> {:error, :invalid_credential}
        end

      _other_or_unsigned ->
        {:error, :invalid_credential}
    end
  end

  # A signed limit, in Unix milliseconds, judged as the signature library
  # judges a token's age, on its clock (`System.os_time/1`):
  # `:expired_credential` once it has passed.
  defp unexpired(limit_ms) do
    if System.os_time(:millisecond) <= limit_ms, do: :ok, else: {:error, :expired_credential}
  end

  # The row the bearer names, in the athanor the bearer names. A bearer is
  # signed, so a missing row is a row retention already removed: a frame
  # discarded long enough ago that nothing opens.
  defp frame_row(instance, athanor_id, id) do
    case Arca.FrameCredentials.get(Prima.Actor.in_athanor(instance, athanor_id), id) do
      {:ok, row} -> {:ok, row}
      {:error, :not_found} -> {:error, :revoked}
      {:error, _unreadable} -> {:error, :unavailable}
    end
  end

  defp frame_state(%{state: "active"}), do: :ok
  defp frame_state(%{state: "suspended"}), do: {:error, :suspended}
  defp frame_state(%{state: _revoked}), do: {:error, :revoked}

  defp frame_claims(row, bound) do
    case source_kind(row.source_kind) do
      {:ok, source_kind} ->
        %{
          user_id: row.user_id,
          athanor_id: row.athanor_id,
          user_generation: bound.user_generation,
          athanor_generation: bound.athanor_generation,
          source_kind: source_kind,
          source_id: row.source_id
        }

      # A row whose source kind does not read cannot be held to any
      # standing: it is held to one that refuses.
      :error ->
        %{
          user_id: row.user_id,
          athanor_id: row.athanor_id,
          user_generation: 0,
          athanor_generation: 0,
          source_kind: :api_key,
          source_id: row.source_id
        }
    end
  end

  # The frame the context's person holds in the context's athanor; any
  # other person's row reads as absent.
  defp own_frame(%Context{athanor_id: athanor_id, user_id: user_id} = ctx, id)
       when is_binary(athanor_id) and athanor_id != "" and is_binary(user_id) do
    case stored(Arca.FrameCredentials.get(Context.actor(ctx), id)) do
      {:ok, %{user_id: ^user_id} = row} -> {:ok, row}
      {:ok, _theirs} -> {:error, :not_found}
      {:error, _} = refusal -> refusal
    end
  end

  defp own_frame(%Context{}, _id), do: {:error, :no_athanor}

  # A store that cannot answer is `:unavailable` to every caller of this
  # module, never the storage layer's own word.
  defp stored({:error, :database_error}), do: {:error, :unavailable}
  defp stored(other), do: other
end
