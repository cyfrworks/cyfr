# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Vault.OAuthGrant do
  @moduledoc """
  The initial OAuth authorization for a vault entry — entry-keyed,
  never reagent-keyed. `authorize_url/2` starts a browser grant for a
  new or existing `kind: "oauth"` vault entry; `complete/4` (driven by
  the callback route) exchanges the code and seals the token bundle into
  the entry's material.

  Authorization endpoints live on the entry (they are binding fields,
  covered by the derived binding digest) and are fixed when it is
  created: a new entry takes its provider's preset
  (`Sanctum.Vault.OAuth.preset/1`) or, for a provider with none, the
  endpoints the request names; a re-auth uses the entry's stored
  endpoints exactly and takes no new ones, and a grant whose target's
  endpoints are no longer the entry's writes nothing
  (`:endpoints_immutable`). So what re-auth talks to is exactly what
  the entry was made for. Provider client credentials come from
  `Sanctum.ProviderCredentials` by tenant; a reagent manifest is never
  consulted.

  The two completion classes mirror `Sanctum.Vault`'s rotate/rebind
  split:

    * same binding (ordinary re-auth) — material replaced under the
      `payload_rev` CAS; `needs_reauth` clears.
    * changed scopes — the scopes move with the bundle granted for them,
      the only way an entry's scopes change; the derived binding digest
      moves, and each use checks the entry as it now is.

  The scopes an entry binds are the ones the provider answered it was
  granted, when its token response names them, and the requested set
  when it names none; an answer naming a scope the grant did not ask for
  writes nothing.

  `complete/4` runs with no browser Context:
  proof-of-initiation is the single-use 256-bit `state`
  (delete-on-read, 2-minute TTL) plus the server-held PKCE verifier, and
  the interactive-class check happened at `authorize_url/2` when the
  pending record was minted. The pending record carries the Context that
  check passed for and the `Prima.Actor` it projects, so the callback acts
  with authority derived from the session that started the grant and
  never from a tenant named in a row it reads — and that standing is read
  again before the credential is written: a session-backed context is
  revalidated (`Sanctum.Caller.revalidate_session/1`), anything else is
  held to the channel rule (`Sanctum.Tenancy.channel_active?/3`). A grant
  a paired device started is written in a transaction that holds the
  device's client and certificate (`Sanctum.Issuance.device_hold/1`), so a
  revocation that commits after that revalidation writes nothing either.
  """

  require Logger
  require Sanctum.Issuance

  alias Sanctum.CipherAAD
  alias Sanctum.Consent.Authz
  alias Sanctum.Context
  alias Sanctum.Vault.OAuth, as: VaultOAuth
  alias Sanctum.Vault.Payload
  alias Sanctum.VaultReader

  @pending_ttl_ms 120_000

  @doc """
  Start a browser authorization for a vault entry.

  Two shapes:

    * `%{entry_id: id, scopes: [...]?}` — re-authorize an existing oauth
      entry. Endpoints and provider come from the entry's own binding
      fields, and naming `endpoints` beside `entry_id` is refused
      `:endpoints_immutable`. Scopes are the entry's unless the request
      names others: re-authorization is the one way an entry's scopes
      change, and its callback rebinds them with the bundle granted for
      them. Naming an empty list is refused `:scopes_required`.
    * `%{name: n, provider: p, scopes: [...], endpoints: %{...}?,
      destination: %{...}, disclose: boolean?}` — a new entry. A provider
      with a preset (`Sanctum.Vault.OAuth.preset/1`) takes the preset's
      endpoints, and naming any beside it is refused
      `:endpoints_preset_conflict`; any other provider must name them
      (`:endpoints_required`): `authorize_url` + `token_url` (https),
      optional `auth_style` / `extra_params`
      (`Sanctum.Vault.OAuth.validate_endpoints/1`). The new entry's
      `destination`, where its token may go, is required
      (`:destination_required`) and held to `Prima.Destination`'s grammar
      as `Sanctum.Vault.create/2` holds it; it is attach-only unless
      `disclose` is true. Both are the entry's once the grant completes.

  Starting one is a sensitive change (`credential_entry`): the grant it
  completes seals a credential into the vault. A provider the athanor
  holds no OAuth client for is refused `{:oauth_client_required,
  provider}` before any confirmation is asked.

  Returns `{:ok, %{url, state, redirect_uri}}`.
  """
  @spec authorize_url(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def authorize_url(%Context{} = ctx, params) when is_map(params) do
    # The client is read before the fresh confirmation: a grant that cannot
    # start without one is refused for it, never confirmed first.
    with {:ok, :interactive} <- Authz.authorize_interactive(ctx),
         {:ok, target} <- resolve_target(ctx, params),
         {:ok, creds} <- provider_creds(ctx.instance, ctx.athanor_id, target.provider),
         :ok <- Authz.confirm(ctx, :credential_entry, change(params, target)) do
      endpoints = target.endpoints
      state = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      code_verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      code_challenge =
        :crypto.hash(:sha256, code_verifier) |> Base.url_encode64(padding: false)

      redirect_uri = redirect_uri(ctx.instance)

      pending = %{
        target: target,
        redirect_uri: redirect_uri,
        code_verifier: code_verifier,
        context: ctx,
        actor: Context.actor(ctx)
      }

      Sanctum.CyfrCache.put(ctx.instance, {:vault_oauth_pending, state}, pending, @pending_ttl_ms)

      # Provider-specific knobs go UNDER the parameters this server minted:
      # `extra_params` is caller data (an entry's stored endpoints), and
      # merging it over the top would let it hand back its own `state`,
      # `redirect_uri` or a `code_challenge_method` of "plain" — downgrading
      # PKCE and substituting the very values the callback checks. Reserved
      # keys are refused outright at validation, so this ordering is the
      # belt behind that brace.
      query =
        (endpoints["extra_params"] || %{})
        |> Map.merge(%{
          "client_id" => creds["client_id"],
          "redirect_uri" => redirect_uri,
          "response_type" => "code",
          "scope" => Enum.join(target.scopes, " "),
          "state" => state,
          "code_challenge" => code_challenge,
          "code_challenge_method" => "S256"
        })

      url = endpoints["authorize_url"] <> "?" <> URI.encode_query(query)
      {:ok, %{url: url, state: state, redirect_uri: redirect_uri}}
    end
  end

  @doc """
  The change starting the grant `params` names confirms
  (`Sanctum.Consent.Authz`'s `credential_entry`), refused as
  `authorize_url/2` refuses a grant that cannot start.
  """
  @spec authorize_change(Context.t(), map()) :: {:ok, map()} | {:error, term()}
  def authorize_change(%Context{} = ctx, params) when is_map(params) do
    with {:ok, target} <- resolve_target(ctx, params), do: {:ok, change(params, target)}
  end

  # What a re-authorization shows and cannot shorten: where the stored
  # entry may go, which a rebind narrows without a confirmation.
  @narrow "It holds what this credential allows today. First narrow it to less, which needs no " <>
            "confirmation, then connect it again."

  # The scopes a re-authorization asks again when it names none are the
  # stored entry's, which only a new grant changes.
  @fewer "It asks for every scope this credential holds. Connect the account as a new credential " <>
           "that asks for fewer, then delete this one."

  # The entry by name, its provider and scopes, where its token may be sent
  # and whether a reagent may read it, as a new credential's confirmation
  # shows them: a new entry's as the request names them, a stored one's as
  # it stands.
  defp change(params, target) do
    account = VaultOAuth.account_details(target.provider, target.endpoints, target.scopes)
    binding = Sanctum.Vault.create_details(target.destination, %{}, not target.attach_only)

    %{
      operation: "vault.authorize",
      arguments: params,
      resource: target.name,
      details: Map.merge(account, binding),
      stored: stored(params, target)
    }
  end

  defp stored(_params, %{kind: :new}), do: %{}

  defp stored(params, %{kind: :existing}) do
    binding = %{"hosts" => @narrow, "paths" => @narrow}
    if Map.get(params, :scopes), do: binding, else: Map.put(binding, "scopes", @fewer)
  end

  @doc """
  Complete a pending grant: exchange the code, seal the bundle into the
  entry (minting it for a `:new` target), apply rotate-vs-rebind
  semantics, and clear `needs_reauth`.

  Returns `{:ok, %{entry_id, name, provider, rebound: bool}}`;
  `{:error, :unknown_state}` when no pending grant matches — the callback
  answers 400, since an expired or foreign `state` proves nothing. The
  grant's actor must still stand where it started the grant, read before
  the exchange and again before anything is written: `{:error,
  :unauthenticated}` when it does not — the presented `state` opens
  nothing — and `{:error, :unavailable}` when the store cannot say, or
  when a remote person's identity cannot be confirmed fresh. A token
  response naming a scope outside the request is `{:error,
  :scopes_not_requested}` and stores nothing.
  """
  @spec complete(Prima.Instance.t(), String.t(), String.t(), String.t()) ::
          {:ok, map()} | {:error, term()}
  def complete(instance, state, code, redirect_uri) do
    # Standing is read before the code is spent at the provider and again
    # after, since the exchange is an outbound round trip a revocation can
    # land inside.
    with {:ok, pending} <- fetch_pending(instance, state),
         :ok <- validate_redirect_uri(pending, redirect_uri),
         {:ok, _before} <- still_standing(pending),
         {:ok, creds} <-
           provider_creds(instance, pending.actor.athanor_id, pending.target.provider),
         {:ok, response} <- exchange(pending, creds, code, redirect_uri),
         {:ok, scopes} <- granted_scopes(pending.target.scopes, response),
         {:ok, standing} <- still_standing(pending),
         {:ok, hold} <- write_hold(standing) do
      bundle = %{
        "access_token" => response["access_token"],
        "refresh_token" => response["refresh_token"],
        "expires_at" => VaultOAuth.compute_expires_at(response["expires_in"])
      }

      apply_grant(put_in(pending, [:target, :scopes], scopes), bundle, hold) |> unheld()
    end
  end

  # The grant's actor, re-established: a session that started the grant must
  # still be a live session of a standing person focused on the same athanor;
  # any other holder is held to the rule an athanor-owned channel stands by.
  # A remote person whose identity could not be confirmed fresh is paused,
  # not signed out: the callback says to try again, as when the store
  # cannot answer.
  #
  # Answers the revalidated context, which the write is then held by
  # (`write_hold/1`).
  defp still_standing(%{context: %Context{} = ctx, actor: actor}) do
    case Sanctum.Caller.revalidate_session(ctx) do
      {:ok, %Context{} = fresh} -> with :ok <- same_athanor(fresh, actor), do: {:ok, fresh}
      {:error, reason} when reason in [:unavailable, :identity_stale] -> {:error, :unavailable}
      {:error, _refused} -> {:error, :unauthenticated}
    end
  end

  # The write holds what the revalidated context stands on: a paired
  # device's client and certificate, locked in the write's own transaction
  # (`Sanctum.Issuance.device_hold/1`), so a revocation that commits after
  # the revalidation and before the write refuses it; nothing for a
  # session or a channel. A device context with no binding of its own
  # opens nothing.
  defp write_hold(%Context{} = ctx) do
    case Sanctum.Issuance.device_hold(ctx) do
      {:ok, hold} -> {:ok, hold}
      {:error, _no_binding} -> {:error, :unauthenticated}
    end
  end

  # A write its device no longer stands for, any of the standing refusals
  # (`Sanctum.Issuance`), is refused as the recheck refuses one: the
  # presented `state` opens nothing.
  defp unheld({:error, reason}) when Sanctum.Issuance.standing_refusal?(reason),
    do: {:error, :unauthenticated}

  defp unheld(result), do: result

  defp same_athanor(%Context{session_token_hash: hash, athanor_id: athanor_id}, actor)
       when is_binary(hash) do
    if athanor_id == actor.athanor_id, do: :ok, else: {:error, :unauthenticated}
  end

  defp same_athanor(%Context{}, actor), do: channel(actor)

  defp channel(%Prima.Actor{instance: instance, athanor_id: athanor_id, user_id: user_id}) do
    if Sanctum.Tenancy.channel_active?(instance, athanor_id, user_id),
      do: :ok,
      else: {:error, :unauthenticated}
  end

  # ---------------------------------------------------------------------------
  # Target resolution
  # ---------------------------------------------------------------------------

  # An existing entry is re-authorized against exactly the endpoints it
  # was created with: no preset is merged over them, and a request naming
  # endpoints of its own is refused rather than silently ignored. It asks
  # for the scopes the request names, or the entry's own; a grant for other
  # scopes rebinds them at the callback (`rebind_step/2`). A request naming
  # no scopes at all is refused, never a rebind of the entry to none.
  defp resolve_target(ctx, %{entry_id: id} = params) when is_binary(id) do
    with :ok <- no_new_endpoints(params),
         :ok <- scopes_named(params),
         {:ok, entry} <- Arca.VaultStorage.get(Context.actor(ctx), id) do
      cond do
        entry.status == "tombstoned" ->
          {:error, :not_found}

        entry.kind != "oauth" ->
          {:error, {:not_an_oauth_entry, entry.kind}}

        entry.provider_hint == "" ->
          {:error, :provider_unknown}

        true ->
          with {:ok, endpoints} <- stored_endpoints(entry) do
            {:ok,
             %{
               kind: :existing,
               entry_id: entry.id,
               name: entry.name,
               provider: entry.provider_hint,
               endpoints: endpoints,
               scopes: Map.get(params, :scopes) || decode_list(entry.oauth_scopes),
               destination: entry.destination,
               attach_only: entry.attach_only != false
             }}
          end
      end
    end
  end

  # A new entry's endpoints are its provider's preset, or, for a provider
  # with none, the ones the request names; never both and never neither.
  defp resolve_target(_ctx, %{name: name, provider: provider} = params)
       when is_binary(name) and name != "" and is_binary(provider) and provider != "" do
    with :ok <- Sanctum.Vault.previewable_name(name),
         {:ok, endpoints} <- new_endpoints(provider, Map.get(params, :endpoints)),
         {:ok, destination} <- new_destination(params),
         {:ok, disclose} <- Sanctum.Vault.disclose_param(params) do
      {:ok,
       %{
         kind: :new,
         entry_id: nil,
         name: name,
         provider: provider,
         endpoints: endpoints,
         scopes: Map.get(params, :scopes, []),
         destination: destination,
         attach_only: not disclose
       }}
    end
  end

  defp resolve_target(_ctx, _params),
    do: {:error, :target_required}

  # A stored entry's endpoints, held to the rule before they are shown. They
  # are fixed, so one that carries a secret, as an entry made before the rule
  # may, is connected again only as another.
  defp stored_endpoints(entry) do
    case VaultOAuth.validate_endpoints(decode_map(entry.oauth_endpoints)) do
      {:error, {reason, _key}} when reason in [:secret_in_endpoint, :unread_endpoint] ->
        {:error,
         {:invalid_argument,
          "This credential's addresses hold a user name, a password or a secret, or do not read, " <>
            "so they cannot be shown. Connect the account as a new credential without it, then " <>
            "delete this one."}}

      held_or_refused ->
        held_or_refused
    end
  end

  defp no_new_endpoints(params) do
    if is_nil(Map.get(params, :endpoints)), do: :ok, else: {:error, :endpoints_immutable}
  end

  # A new entry names where its token may go; nothing is defaulted.
  defp new_destination(params) do
    case Map.get(params, :destination) do
      nil -> {:error, :destination_required}
      destination -> Sanctum.Vault.destination_text(destination)
    end
  end

  # A re-authorization keeps the entry's scopes when it names none and
  # otherwise names at least one, each a non-empty string.
  defp scopes_named(params) do
    case Map.fetch(params, :scopes) do
      :error -> :ok
      {:ok, nil} -> :ok
      {:ok, [_ | _] = scopes} -> if Enum.all?(scopes, &named_scope?/1), do: :ok, else: refused()
      {:ok, _other} -> refused()
    end
  end

  defp named_scope?(scope), do: is_binary(scope) and String.trim(scope) != ""
  defp refused, do: {:error, :scopes_required}

  defp new_endpoints(provider, given) do
    named? = not (is_nil(given) or given == %{})

    case VaultOAuth.preset(provider) do
      %{endpoints: _} when named? -> {:error, :endpoints_preset_conflict}
      %{endpoints: endpoints} -> {:ok, endpoints}
      nil when named? -> VaultOAuth.validate_endpoints(given)
      nil -> {:error, :endpoints_required}
    end
  end

  # `{:oauth_client_required, provider}` when the athanor holds no client
  # for the provider.
  defp provider_creds(instance, athanor_id, provider) do
    Sanctum.ProviderCredentials.fetch_for_oauth(instance, athanor_id, provider)
  end

  # ---------------------------------------------------------------------------
  # Exchange
  # ---------------------------------------------------------------------------

  defp fetch_pending(instance, state) do
    # Consume state atomically so replayed or concurrent callbacks fail.
    case Sanctum.CyfrCache.take(instance, {:vault_oauth_pending, state}) do
      {:ok, pending} -> {:ok, pending}
      :miss -> {:error, :unknown_state}
    end
  end

  defp validate_redirect_uri(pending, redirect_uri) do
    if Plug.Crypto.secure_compare(to_string(pending.redirect_uri), to_string(redirect_uri || "")) do
      :ok
    else
      {:error, "redirect_uri mismatch"}
    end
  end

  # The code goes to the token endpoint the grant was started against, in
  # its auth style and over https alone (`Sanctum.Vault.OAuth.token_request/4`,
  # the one POST a refresh makes too).
  defp exchange(pending, creds, code, redirect_uri) do
    body_params = %{
      "grant_type" => "authorization_code",
      "code" => code,
      "redirect_uri" => redirect_uri,
      "code_verifier" => pending.code_verifier
    }

    case VaultOAuth.token_request(
           pending.target.provider,
           pending.target.endpoints,
           creds,
           body_params
         ) do
      {:ok, response} ->
        token_response(response)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A token response carries an access token; its `scope` is read by
  # `granted_scopes/2`, before anything is written.
  defp token_response(%{"access_token" => token} = response) when is_binary(token),
    do: {:ok, response}

  defp token_response(_response), do: malformed_response()

  defp malformed_response,
    do: {:error, "token endpoint returned no access_token or a malformed scope"}

  # The scopes the token was granted for: the provider's answer when it
  # names one (`Sanctum.Vault.OAuth.answered_scope/1`), else the requested
  # set, which an answer that is absent or names no scope leaves unchanged
  # (RFC 6749 §5.1). They are what the entry
  # binds, so consent and every dispense reason about the scopes the token
  # reaches, never the ones only asked for. An answer naming a scope
  # outside the request is refused `:scopes_not_requested`, and one whose
  # scope is malformed as a malformed response; nothing is written either
  # way: a token wider than its grant is not one to hold.
  defp granted_scopes(requested, response) do
    sent = requested |> Enum.flat_map(&String.split/1) |> Enum.uniq()

    case VaultOAuth.answered_scope(response) do
      :malformed ->
        malformed_response()

      {:ok, []} ->
        {:ok, requested}

      {:ok, answered} ->
        cond do
          answered -- sent != [] -> {:error, :scopes_not_requested}
          sent -- answered == [] -> {:ok, requested}
          true -> {:ok, Enum.filter(sent, &(&1 in answered))}
        end
    end
  end

  # ---------------------------------------------------------------------------
  # Applying the grant
  # ---------------------------------------------------------------------------

  # A cipher fault (a missing or rotated keyring — `Cipher.encrypt/3`
  # RAISES on those; its success type is `{:ok, binary}` only) at this
  # point is unrecoverable either way: the single-use authorization code
  # is already spent. It is answered as a refusal naming the cause, so the
  # operator reads why and the grant is never left half-applied.
  defp seal(instance, json, aad) do
    Sanctum.Cipher.encrypt(instance, json, aad)
  rescue
    e ->
      Logger.error(
        "[Vault.OAuthGrant] credential seal failed: #{Prima.LogFilter.exception_message(e)}"
      )

      {:error, "credential seal failed — check the crypto keyring"}
  end

  defp apply_grant(%{target: %{kind: :new} = target, actor: actor} = pending, bundle, hold) do
    id = Prima.UUID7.generate_id("vlt")
    aad = CipherAAD.vault_entry(actor.athanor_id, id, target.provider)

    with {:ok, json} <- Payload.encode_material(%{}, bundle),
         {:ok, sealed} <- seal(actor.instance, json, aad) do
      # The binding columns are known before the insert, so the digest
      # derived from them is too: the row lands complete rather than
      # existing for a moment with no cached digest. The tenant is the
      # pending grant's actor and is stamped on by the facade.
      binding = %{
        provider_hint: target.provider,
        field_names: "[]",
        oauth_endpoints: Jason.encode!(target.endpoints),
        oauth_scopes: Jason.encode!(target.scopes),
        destination: target.destination,
        attach_only: target.attach_only
      }

      with {:ok, digest} <- VaultReader.binding_digest(binding),
           attrs =
             Map.merge(binding, %{
               id: id,
               name: target.name,
               kind: "oauth",
               status: "active",
               sealed_payload: sealed,
               binding_digest: digest
             }),
           {:ok, _entry} <- Arca.VaultStorage.put(actor, attrs, hold) do
        broadcast(pending, id, target.name, :create)
        {:ok, %{entry_id: id, name: target.name, provider: target.provider, rebound: false}}
      end
    end
  end

  defp apply_grant(%{target: %{kind: :existing} = target, actor: actor} = pending, bundle, hold) do
    with {:ok, entry} <- Arca.VaultStorage.get(actor, target.entry_id),
         :ok <- still_living(entry),
         :ok <- same_endpoints(entry, target),
         {:ok, fields} <- current_fields(actor, entry) do
      aad = CipherAAD.vault_entry(actor.athanor_id, entry.id, entry.provider_hint)

      with {:ok, json} <- Payload.encode_material(fields, bundle),
           {:ok, sealed} <- seal(actor.instance, json, aad) do
        case commit_grant(actor, entry, target, sealed, hold) do
          {:ok, rebound} ->
            granted(pending, entry, target, rebound)

          {:error, :payload_conflict} ->
            # A concurrent material write landed between authorize and
            # callback. The grant is the fresher credential; one re-read
            # retry, then give up loudly.
            retry_grant(pending, bundle, hold)

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  end

  defp retry_grant(%{target: target, actor: actor} = pending, bundle, hold) do
    case Arca.VaultStorage.get(actor, target.entry_id) do
      {:ok, entry} ->
        # The retry re-runs the first attempt's checks, not just its
        # write: the conflicting writer may have been `vault.revoke`, and
        # fresh live tokens must never re-arm an entry its owner revoked.
        with :ok <- still_living(entry),
             :ok <- same_endpoints(entry, target),
             {:ok, fields} <- current_fields(actor, entry) do
          aad = CipherAAD.vault_entry(actor.athanor_id, entry.id, entry.provider_hint)

          with {:ok, json} <- Payload.encode_material(fields, bundle),
               {:ok, sealed} <- seal(actor.instance, json, aad),
               {:ok, rebound} <- commit_grant(actor, entry, target, sealed, hold) do
            granted(pending, entry, target, rebound)
          end
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Every decision the commit carries out is made HERE, before the
  # transaction opens: whether this grant moves the binding, the digest it
  # moves to and the status a successful re-auth restores. What crosses into Arca is that plan plus the two
  # preconditions the rows must still satisfy — the digest the binding was
  # read at, the field list and the revision the payload was read at — and Arca writes the
  # lot in one transaction or none of it, so a binding that cannot move
  # leaves the old material exactly where it was.
  # `{:error, :payload_conflict}` when another material write landed since
  # `entry` was read.
  defp commit_grant(actor, entry, target, sealed, hold) do
    with {:ok, rebind} <- rebind_step(entry, target) do
      plan = %{
        expected_rev: entry.payload_rev,
        field_names: entry.field_names,
        sealed_payload: sealed,
        # A successful re-auth clears `needs_reauth`, with the material.
        status: if(entry.status == "needs_reauth", do: "active"),
        rebind: rebind
      }

      case Arca.VaultStorage.commit_payload(actor, entry.id, plan, hold) do
        {:ok, _written} ->
          {:ok, rebind != nil}

        {:error, :binding_moved} = error ->
          Logger.error("[Vault.OAuthGrant] rebind failed: #{inspect(error)}")
          {:error, :rebind_bookkeeping_failed}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp granted(pending, entry, target, rebound) do
    broadcast(pending, entry.id, entry.name, if(rebound, do: :rebind, else: :rotate))
    {:ok, %{entry_id: entry.id, name: entry.name, provider: target.provider, rebound: rebound}}
  end

  defp still_living(%{status: "tombstoned"}), do: {:error, :not_found}
  defp still_living(%{status: "revoked"}), do: {:error, :revoked}
  defp still_living(_), do: :ok

  # The endpoints the grant was started against must still be the entry's:
  # a grant never moves them, so one whose target names others writes
  # nothing.
  defp same_endpoints(entry, target) do
    if decode_map(entry.oauth_endpoints) == target.endpoints,
      do: :ok,
      else: {:error, :endpoints_immutable}
  end

  # A re-auth keeps the entry's material fields, so its payload must open:
  # one that does not is damage, refused, never rewritten as empty fields.
  defp current_fields(actor, entry) do
    aad = CipherAAD.vault_entry(actor.athanor_id, entry.id, entry.provider_hint)

    with sealed when is_binary(sealed) <- entry.sealed_payload,
         {:ok, plaintext} <- Sanctum.Cipher.decrypt(actor.instance, sealed, aad),
         {:ok, %{"fields" => fields}} <- Payload.decode(plaintext) do
      {:ok, fields}
    else
      _ -> {:error, :unseal_failed}
    end
  end

  # A grant whose scopes differ from the entry's stored ones is a binding
  # change: the binding moves inside the commit's own transaction. Its
  # endpoints are the entry's (`same_endpoints/2`) and never move. The
  # common re-auth (same binding) is `nil`: nothing to move.
  defp rebind_step(entry, target) do
    stored_scopes = decode_list(entry.oauth_scopes)

    if Enum.sort(stored_scopes) == Enum.sort(target.scopes) do
      {:ok, nil}
    else
      changes = %{oauth_scopes: Jason.encode!(target.scopes)}

      with {:ok, digest} <- VaultReader.binding_digest(Map.merge(entry, changes)) do
        {:ok,
         %{
           from_digest: entry.binding_digest,
           changes: Map.put(changes, :binding_digest, digest)
         }}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------------

  defp broadcast(%{actor: actor}, entry_id, name, verb) do
    meta = Map.put(Sanctum.Vault.standing(actor, entry_id), :name, name)
    Sanctum.Telemetry.vault_entry_changed(actor.instance, actor.athanor_id, entry_id, verb, meta)
  end

  @doc """
  The OAuth callback route, spelled once: the router mounts it, the
  callback controller rebuilds the redirect_uri from it, and the grant
  sends it to the provider, so the three read one wire contract.
  """
  @spec callback_path() :: String.t()
  def callback_path, do: "/auth/oauth/callback"

  @doc """
  The `redirect_uri` this deployment registers with a provider.

  Uses `Sanctum.oauth_return_address/1`: the browser address when the
  server has one, otherwise `http://localhost:<port>`, which a provider
  takes over plain HTTP where it likely refuses the private name. The
  callback needs its single-use state and no session, so it completes on
  the loopback listener under that name, in a browser on the server's
  own machine. Absolute either way — a provider cannot redirect to a path.
  """
  @spec redirect_uri(Prima.Instance.t()) :: String.t()
  def redirect_uri(instance) do
    Sanctum.oauth_return_address(instance) <> callback_path()
  end

  defp decode_map(nil), do: %{}

  defp decode_map(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  defp decode_list(nil), do: []

  defp decode_list(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, list} when is_list(list) -> list
      _ -> []
    end
  end
end
