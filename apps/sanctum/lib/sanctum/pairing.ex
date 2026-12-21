# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Pairing do
  @moduledoc """
  The devices connected here, which changes need a fresh confirmation,
  and which clients can give one.

  Three facts stay apart: who a person is, established by their session;
  which devices they have connected; and whether a change needs a fresh
  confirmation. None of them is a rank, and the rule is the same for every
  person: members stay equals.

  ## The devices connected here

  A device of a person's account comes here by its hello
  (`Sanctum.DeviceUnlock`), which pairs it as a paired client that is a
  key of the account (`kid`) and issues its first certificate under this
  CYFR's installation key (`Sanctum.DeviceCerts`).

    * `renew/2` — a paired device's replacement certificate, through its
      device channel's renewal exchange alone: after the channel verified
      a fresh `renew` challenge it issued and holds against the key the
      paired-client row stores (`Sanctum.DeviceCerts.verify_connect/4`),
      with the proof consumed once, and only while the client and its
      person stand; a revoked client is never revived. The certificate is
      issued under the account head this CYFR holds now, under the
      issuance fence.
    * `remove/2` — a person removes one of their active paired clients from this
      CYFR, with its certificates and the confirmations it confirmed, in
      one transaction: a device's row becomes `removed`
      (`Arca.PairedClients.remove/2`), so its next hello here is refused
      until they allow it again, and a passkey's is signed out, revoked
      (`Arca.PairedClients.revoke/2`), since a passkey is shared by every
      browser that syncs it and signing in with it again brings it back.
      A sensitive change (`pairing_revocation`). Its key stays on the
      account: removing a key from the account, at the account's own
      pages, ends it everywhere.
    * `allow_again/2` — a person allows a device they removed back: its
      row becomes `revoked`, so its next hello pairs it anew
      (`Arca.PairedClients.allow_again/4`). A sensitive change
      (`pairing_readmission`), its confirmation consumed in that write's
      owned transaction.
    * `approve/2` — a person allows one installation of the CYFR app onto
      this server's device list by its whole request, as an install row
      of theirs (`Arca.PairedClients.record_install/3`), so the link
      serves it (`Sanctum.Link`). A sensitive change
      (`pairing_approval`), its confirmation consumed in that write's
      owned transaction. A typed code names its request once, through
      `resolve/2`, and what is approved is the request it named.
    * `remove/2` covers an installation too: its row becomes `removed`
      with what came through it (`Arca.PairedClients.remove/2`), and the
      link ends its connections at once.
    * `list/1` — the person's paired clients in the athanor in focus that
      stand or were removed here, a protected device's with what it
      reports of its disks (`Sanctum.DeviceUnlock.storage/3`), and an
      installation's with its code and its path (`Sanctum.Link.path/2`).
    * `installs/1` — every installation on this server's device list,
      whoever's, each with its person, code and path: the platform
      administrator's alone, refused to anyone else.

  ## After a declared restore

  A declared restore suspends every paired client and revokes every
  certificate (`Arca.SecurityTransitions`), and nothing re-enables them: a
  device comes back by a fresh hello, which pairs it anew. What the person
  re-enables is an API key or a webhook they created
  (`Sanctum.ApiKey.reenable/2`, `Sanctum.Webhook.reenable/2`), each a
  sensitive change (`:restore_reenable`); `restore_checklist/1` lists
  those and what the restore asked for again in their athanor.

  ## The action table

  Each action a confirmation can concern, and what it needs:

  | Action | Needs |
  |---|---|
  | `:grant` | the session |
  | `:approval` | the session |
  | `:credential_entry` | a fresh confirmation |
  | `:credential_issuance` | a fresh confirmation |
  | `:credential_sharing` | a fresh confirmation |
  | `:vault_unlock` | a fresh confirmation |
  | `:home_transfer` | a fresh confirmation |
  | `:pairing_revocation` | a fresh confirmation |
  | `:pairing_readmission` | a fresh confirmation |
  | `:pairing_approval` | a fresh confirmation |
  | `:restore_reenable` | a fresh confirmation |
  | `:program_definition` | a fresh confirmation |
  | `:question_always_any` | a fresh confirmation |
  | `:platform_admin_marking` | a fresh confirmation, the platform administrator's |
  | `:disk_removal` | a fresh confirmation, the platform administrator's |

  `sensitive?/1` answers the table. `vault_unlock` and `home_transfer`
  are sensitive, and no operation makes either. `credential_sharing` is
  offering a key to more people than before: a new share
  (`share.create`) and a share's audience
  widened to everyone or to another group (`share.set_audience`), decided
  by `Sanctum.Shares`. Whether a change widens is decided from the stored
  row, and the confirmation is asked only then. `program_definition` is a
  program row's whole definition, decided by `Opus.Programs.Operations`:
  adding one, every update that changes it, and its removal.
  `question_always_any` is a reagent's action allowed always, for every
  caller, decided by `Sanctum.Questions`: the widest answer a person can
  give a reagent's question, on its card or set beforehand. Every other
  answer needs the session. `disk_removal` is a platform administrator's
  removal of an archived person's disk, every kept folder of theirs and
  their `/work` with it, decided by `Opus.Programs.remove_disk/2` and
  asked through `Sanctum.Consent.confirm_disk_removal/2`.

  The platform administrator's rows (`administrators_only?/1`) stand only
  while the person confirming can still act as one, read from the store
  in the transaction that consumes the confirmation, under the
  administrators' lock (`Arca.PendingConfirmations.consume/4`), never
  from a mark a context carried in. Each is decided with
  `Sanctum.Consent.Authz.confirm/3`, whose consumption is that
  transaction alone.

  `sensitive?/1` is what the deciding sites ask
  (`Sanctum.Consent.Authz.confirm/3`): the table's answer, so a sensitive
  change needs a pending confirmation that a key of the person's account
  confirmed, whoever makes it. No setting or client turns a row off: the
  table is this module's constant, the same at every home.

  ## Who can confirm

  `can_confirm?/1` answers whether the context has a person behind it who
  can give a proof: a signed-in browser session (`:session`), or a paired
  device (`:device`) whose paired client stands, read here
  (`Sanctum.DeviceCerts.client_standing/1`). A key, a guest body, a
  tincture, a webhook, a schedule and the system confirm nothing. The system layer reads it to hide a control and never
  decides by it: the operation a confirmation dispatches is decided where
  the change is.
  """

  alias Prima.DeviceCert
  alias Prima.DeviceCert.{Challenge, Proof}
  alias Prima.Identity.Encoding
  alias Sanctum.{Context, DeviceCerts}
  alias Sanctum.Consent.Authz

  # The administrator's preference naming the last restore whose people
  # they were told of and put away (`put_away_people/2`).
  @people_seen "restore_people_seen"

  @table %{
    grant: :session,
    approval: :session,
    credential_entry: :fresh,
    credential_issuance: :fresh,
    credential_sharing: :fresh,
    vault_unlock: :fresh,
    home_transfer: :fresh,
    pairing_revocation: :fresh,
    pairing_readmission: :fresh,
    pairing_approval: :fresh,
    restore_reenable: :fresh,
    program_definition: :fresh,
    question_always_any: :fresh,
    platform_admin_marking: :administrators,
    disk_removal: :administrators
  }

  @typedoc "An action the table names."
  @type action ::
          :grant
          | :approval
          | :credential_entry
          | :credential_issuance
          | :credential_sharing
          | :vault_unlock
          | :home_transfer
          | :pairing_revocation
          | :pairing_readmission
          | :pairing_approval
          | :restore_reenable
          | :program_definition
          | :question_always_any
          | :platform_admin_marking
          | :disk_removal

  @typedoc "A paired client and the certificate it connects under."
  @type paired :: %{client_id: String.t(), certificate: DeviceCert.t()}

  @typedoc """
  What a device submits to `renew/2`: its client, its device key and its
  proof, as its channel forwards it (`Prima.DeviceCert.Proof`'s JSON map).
  """
  @type renewal :: %{
          required(:client_id) => String.t(),
          required(:device_key) => binary(),
          required(:proof) => map()
        }

  @typedoc """
  The refusals, beside the ones passed on from the stores, the gate's
  standing checks and a confirmation:

    * `:proof_refused` — the proof does not answer the challenge under the
      device key the client's row stores, or the challenge is not one this
      CYFR issued for that client.
    * `:stale_head` — the account's head moved while the certificate was
      issued: nothing was written, and the next renewal issues under the
      new head.
    * `:not_standing` — the person is denied, the athanor archived or the
      athanor no longer theirs.
    * `:revoked` — the paired client was revoked.
    * `:renewal_exchange_only` — a renewal from anything but the renewal
      exchange of the client's own device channel: an ordinary device
      context, a session or any other.
    * `:replayed` — a renewal proof already consumed.
    * `:unavailable` — the store could not answer.
  """
  @type refusal ::
          :proof_refused
          | :stale_head
          | :not_standing
          | :revoked
          | :renewal_exchange_only
          | :replayed
          | :unavailable
          | term()

  # ---------------------------------------------------------------------------
  # The devices connected here
  # ---------------------------------------------------------------------------

  @doc """
  Issue a paired device's replacement certificate (the module doc).

  `ctx` is the renewal exchange's context and no other: the one the
  device channel obtains from `Sanctum.DeviceCerts.verify_connect/4` for
  a `renew` proof against the challenge the channel issued and holds,
  which names the client and carries no certificate and so no deadline.
  An ordinary device context, one established under a certificate, is
  refused `:renewal_exchange_only`, so an intent naming `pairing.renew`
  issues nothing; so is every other context. `renewal` names that client,
  its device key and the proof (`t:renewal/0`) the channel verified.

  The proof is held again here: a `renew` challenge for this home, the
  context's athanor and client and the device key the paired-client row
  stores, signed by that key and unexpired. The client must stand, and
  its person keep their standing and athanor. Then
  the proof is consumed: its challenge's nonce is claimed once, durably,
  for the challenge's lifetime (`Arca.RequestRateWindows`, a bound of one
  per nonce), so of any number of renewals presenting one proof, on any
  member, one alone goes on to issue, and every other is `:replayed`. A
  proof consumed by an issuance that then fails is spent: the glass asks
  for another challenge. The certificate is issued under the account head
  this CYFR holds for the person now and recorded under the issuance
  fence (`Sanctum.DeviceCerts.issue/5`): a head that moves meanwhile is
  `:stale_head`. Answers `t:paired/0`.
  """
  @spec renew(Context.t(), renewal()) :: {:ok, paired()} | {:error, refusal()}
  def renew(
        %Context{
          auth_method: :device,
          authenticated: authenticated?,
          credential_deadline: nil,
          client_id: client_id,
          user_id: user_id,
          athanor_id: a
        } = ctx,
        %{client_id: client_id, device_key: device_key, proof: proof}
      )
      when authenticated? == true and is_binary(client_id) and is_binary(user_id) and
             is_binary(a) and is_binary(device_key) do
    now = DeviceCerts.now()

    with {:ok, proof} <- read_proof(proof),
         :ok <- renewal_proof(proof, ctx, device_key, now),
         {:ok, client} <- DeviceCerts.paired_client(ctx.instance, a, user_id, client_id),
         :ok <- stored_key(client, device_key),
         {:ok, _standing} <- DeviceCerts.standing(ctx.instance, user_id, a),
         {:ok, head} <- account_head(ctx.instance, user_id),
         :ok <- consumed(ctx.instance, proof),
         {:ok, certificate} <-
           DeviceCerts.issue(
             ctx.instance,
             client,
             head,
             ctx.entry,
             Sanctum.Link.via(ctx.instance, ctx.entry, ctx.peer)
           ) do
      {:ok, %{client_id: client_id, certificate: certificate}}
    end
  end

  def renew(%Context{}, _renewal), do: {:error, :renewal_exchange_only}

  defp renewal_proof(%Proof{challenge: %Challenge{} = presented} = proof, ctx, device_key, now) do
    with {:ok, home} <- Sanctum.SignIn.audience(ctx.instance, ctx.entry) do
      expected = %Challenge{
        presented
        | purpose: :renew,
          home: home,
          athanor: ctx.athanor_id,
          client_id: ctx.client_id,
          device_key: device_key
      }

      with :ok <- issued_window(proof, now), do: verified(Proof.verify(proof, expected, now))
    end
  end

  # The account head this CYFR holds for the person now: the head a
  # renewed certificate is issued under.
  defp account_head(instance, user_id) do
    case Arca.PersonIdentities.get(Prima.Actor.system(instance), user_id) do
      {:ok, %{head_hash: head}} when is_binary(head) -> {:ok, head}
      {:ok, _none} -> {:error, :not_standing}
      {:error, :not_found} -> {:error, :not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  defp stored_key(%{device_public_key: device_key}, device_key), do: :ok
  defp stored_key(_client, _device_key), do: {:error, :proof_refused}

  # A renewal proof is consumed once: its challenge's nonce, claimed in a
  # window of one, as wide as the challenge lives, which every member
  # shares and a conditional write decides. The claim is a pre-
  # authentication bound (`Arca.RequestRateWindows`), keyed by the nonce the
  # channel drew, and a second claim of one nonce finds the bound spent.
  defp consumed(instance, %Proof{challenge: %Challenge{nonce: nonce}}) do
    case Arca.RequestRateWindows.claim(
           Prima.Actor.system(instance),
           :device_renewal_proof,
           Encoding.b64(nonce),
           1,
           Challenge.lifetime_ms()
         ) do
      :ok -> :ok
      {:error, {:rate_limited, _retry_after_ms}} -> {:error, :replayed}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  Remove the paired client `client_id`, one of the context person's in
  the athanor in focus, from this CYFR, with its certificates and the
  confirmations it confirmed: a device's row becomes `removed`
  (`Arca.PairedClients.remove/2`) and a passkey's is signed out
  (`Arca.PairedClients.revoke/2`). A sensitive change
  (`pairing_revocation`, `Sanctum.Consent.Authz.confirm/3`). Once the
  removal commits it is announced as a standing change of the person
  (`Sanctum.Telemetry.sessions_revoked/4`), so every holder of their
  context, the client's device channel among them, reads the standing
  again at once rather than at its next ping, and the channel refuses the
  client and closes. Answers the client's row as removed or revoked. Only
  an active client is removed: one that is not, a stale id of a revoked
  or removed row among them, is `{:not_found, "paired client", id}`, with
  nothing asked or changed.

  Until a lost device is removed, what it cached and the device key it
  holds are the exposure: that key renews its certificate while the
  pairing stands (`renew/2`), so a certificate's expiry does not end it.
  The removal erases nothing the device already received.
  """
  @spec remove(Context.t(), String.t()) :: {:ok, map()} | {:error, refusal()}
  def remove(%Context{} = ctx, client_id) when is_binary(client_id) do
    with :ok <- person_focused(ctx),
         {:ok, %{standing: "active"} = client} <- own_client(ctx, client_id) do
      remove_client(ctx, client)
    else
      {:ok, %{}} -> {:error, {:not_found, "paired client", client_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  # The confirmation names the client by the name the person sees for it;
  # a client with none, or with one the preview cannot hold, is named by
  # nothing rather than by its id, and the removal goes on.
  defp remove_client(ctx, %{id: client_id} = client) do
    with :ok <-
           Authz.confirm(ctx, :pairing_revocation, %{
             operation: "pairing.remove",
             arguments: %{"client_id" => client_id},
             resource: previewable(Map.get(client, :display_name)),
             details: %{"kind" => kind(client)}
           }) do
      case retired(Context.actor(ctx), client) do
        {:ok, row} ->
          # An installation's connections end first, so nothing it opened
          # outlives the commit by a message. The announcement then makes
          # each listener revalidate, never drop unread: a holder of the
          # person's context whose own credential still stands keeps it,
          # and only the revoked client's goes.
          :ok = unlinked(ctx.instance, row)

          :ok =
            Sanctum.Telemetry.sessions_revoked(
              ctx.instance,
              row.user_id,
              :device_removed,
              row.revoked_session_hashes
            )

          {:ok, row}

        {:error, :not_found} ->
          {:error, {:not_found, "paired client", client_id}}

        {:error, :database_error} ->
          {:error, :unavailable}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # What the client is, as its confirmation says it and as the operation's
  # sentence turns on it: how `retired/2` ends it.
  defp kind(%{source_kind: "device_cert"}), do: "device"
  defp kind(%{source_kind: "install"}), do: "CYFR app"
  defp kind(_signs_in_again), do: "passkey"

  # A device and an installation stay out until their person allows them
  # again; a passkey, shared by every browser that syncs it, is signed out.
  defp retired(actor, %{source_kind: kind, id: id}) when kind in ["device_cert", "install"],
    do: Arca.PairedClients.remove(actor, id)

  defp retired(actor, %{id: id}), do: Arca.PairedClients.revoke(actor, id)

  defp unlinked(instance, %{source_kind: "install", source_id: peer}),
    do: Sanctum.Link.changed(instance, [peer])

  defp unlinked(_instance, _client), do: :ok

  @doc """
  Allow the installation of the CYFR app whose request is `request`
  (`cyfr-join/1/<key>`, `Sanctum.Link.request_key/1`) onto this server's
  device list, as the context person's in the athanor in focus: an install
  row with exactly that key (`Arca.PairedClients.record_install/3`). A
  sensitive change (`pairing_approval`) whose record names the whole
  request, confirmed by a key of the person's account: checked first
  (`Sanctum.Consent.Authz.check/3`) and consumed inside the write's owned
  transaction, as `allow_again/2`'s is. A request reached by a typed code
  is the one `resolve/2` answered, so confirming writes the key the record
  names whatever the pending requests hold by then. Once the row commits
  the link reads the installation's standing again (`Sanctum.Link.changed/2`)
  and serves its next request.

  Refused `:install_request_invalid` for text that is no request,
  `:install_removed` while the person's or anyone's removed install row
  holds the key, until it is allowed again, and `:install_listed` while an
  active one does. Answers the install row.
  """
  @spec approve(Context.t(), String.t()) :: {:ok, map()} | {:error, refusal()}
  def approve(%Context{} = ctx, request) when is_binary(request) do
    with :ok <- person_focused(ctx),
         {:ok, peer} <- requested(request),
         change = approval(peer),
         :ok <- Authz.check(ctx, :pairing_approval, change),
         {:ok, row} <-
           Arca.PairedClients.record_install(
             Context.actor(ctx),
             %{user_id: ctx.user_id, tunnel_key: Base.decode16!(peer, case: :lower)},
             also: fn _row ->
               with :ok <- Authz.consume(ctx, {:pairing_approval, change}), do: {:ok, :consumed}
             end
           ) do
      Authz.consumed(ctx)
      :ok = Sanctum.Link.changed(ctx.instance, [peer])
      {:ok, row}
    else
      {:error, :removed} -> {:error, :install_removed}
      {:error, :conflict} -> {:error, :install_listed}
      {:error, :database_error} -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The pending request a person's typed code names (`Sanctum.Link.resolve/2`),
  with the check the person compares with the installation's own screen:
  `{:ok, %{request: request, check: check}}`; `:install_code_unknown` for
  none, and `:install_code_ambiguous` for a code two pending requests
  share, which are both dropped. The code is resolved here once: what a
  person then approves is the request it answered (`approve/2`).
  """
  @spec resolve(Context.t(), String.t()) ::
          {:ok, %{request: String.t(), check: String.t()}} | {:error, refusal()}
  def resolve(%Context{} = ctx, code) when is_binary(code) do
    with :ok <- person_focused(ctx) do
      case Sanctum.Link.resolve(ctx.instance, code) do
        {:ok, peer} ->
          {:ok, %{request: Sanctum.Link.request(peer), check: Sanctum.Link.code(peer).check}}

        {:error, :no_match} ->
          {:error, :install_code_unknown}

        {:error, :ambiguous} ->
          {:error, :install_code_ambiguous}
      end
    end
  end

  defp requested(request) do
    case Sanctum.Link.request_key(request) do
      {:ok, peer} -> {:ok, peer}
      :error -> {:error, :install_request_invalid}
    end
  end

  # The record names the whole request and the installation's code, which
  # is what the approving person compares with its screen.
  defp approval(peer) do
    %{
      operation: "pairing.approve",
      arguments: %{"request" => Sanctum.Link.request(peer)},
      resource: "CYFR app " <> Sanctum.Link.code(peer).code
    }
  end

  @doc """
  Allow the device `client_id`, one the context person removed from this
  CYFR in the athanor in focus, back: its row becomes `revoked`
  (`Arca.PairedClients.allow_again/4`), so the device's next hello pairs
  it anew. A sensitive change (`pairing_readmission`), confirmed by a key
  of the person's account: the confirmation is checked first
  (`Sanctum.Consent.Authz.check/3`) and consumed inside the write's owned
  transaction (`Sanctum.Consent.Authz.consume/2`), so a member that lost
  its slot changes nothing (`:not_owner`) and a write that rolls back
  leaves the confirmation unspent. A client that is not one of theirs
  removed here is `{:not_found, _, _}`. An installation's row moves from
  removed to revoked, both of which the link refuses, so its key reaches
  nothing until its request is approved anew (`approve/2`), which tells
  the link. Answers the client's row as revoked.
  """
  @spec allow_again(Context.t(), String.t()) :: {:ok, map()} | {:error, refusal()}
  def allow_again(%Context{} = ctx, client_id) when is_binary(client_id) do
    with :ok <- person_focused(ctx),
         {:ok, %{standing: "removed"} = client} <- own_client(ctx, client_id),
         change = readmission(client),
         :ok <- Authz.check(ctx, :pairing_readmission, change),
         {:ok, row} <-
           Arca.PairedClients.allow_again(Context.actor(ctx), ctx.user_id, client_id,
             verify: fn _row -> Authz.consume(ctx, {:pairing_readmission, change}) end
           ) do
      Authz.consumed(ctx)
      {:ok, row}
    else
      {:ok, %{}} -> {:error, {:not_found, "removed device", client_id}}
      {:error, :not_found} -> {:error, {:not_found, "removed device", client_id}}
      {:error, :database_error} -> {:error, :unavailable}
      {:error, reason} -> {:error, reason}
    end
  end

  defp readmission(%{id: client_id} = client) do
    %{
      operation: "pairing.allow_again",
      arguments: %{"client_id" => client_id},
      resource: previewable(Map.get(client, :display_name))
    }
  end

  defp previewable(name) do
    if Prima.Identity.Encoding.text?(name, Prima.Confirmation.Preview.max_text()),
      do: name,
      else: nil
  end

  defp own_client(ctx, client_id) do
    case Arca.PairedClients.list(Context.actor(ctx), user_id: ctx.user_id, standing: :all) do
      {:ok, rows} ->
        case Enum.find(rows, &(&1.id == client_id)) do
          nil -> {:error, {:not_found, "paired client", client_id}}
          row -> {:ok, row}
        end

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  @doc """
  The context person's paired clients in the athanor in focus that are
  active or that they removed here, oldest first, the passkeys of their
  account that signed in here among them (`Sanctum.SignIn` records
  them): each with its id, the account key it stands on (`kid`, nil for
  an installation of the app), its standing (`active` or `removed`), the
  credential it stands on (`device_cert` or `passkey`), when it was
  paired or first signed in here, when its current certificate expires
  (nil for none current, and always for a passkey and a removed device),
  whether it is the client `ctx` itself came through, what holds a
  device's key, its name and its storage, and an installation's code and
  the path its connection takes now (`Sanctum.Link.path/2`; nil for
  every other client).
  """
  @spec list(Context.t()) :: {:ok, [map()]} | {:error, refusal()}
  def list(%Context{} = ctx) do
    actor = Context.actor(ctx)

    with :ok <- person_focused(ctx) do
      case Arca.PairedClients.list(actor, user_id: ctx.user_id, standing: [:active, :removed]) do
        {:ok, rows} -> {:ok, Enum.map(rows, &listed(actor, &1, ctx))}
        {:error, _unanswered} -> {:error, :unavailable}
      end
    end
  end

  defp listed(actor, row, ctx) do
    expires_at =
      case Arca.DeviceCertificates.current(actor, row.id) do
        {:ok, certificate} -> certificate.expires_at
        {:error, _none} -> nil
      end

    %{
      client_id: row.id,
      kid: row.kid,
      standing: row.standing,
      source: row.source_kind,
      paired_at: row.inserted_at,
      certificate_expires_at: expires_at,
      current: row.id == ctx.client_id or row.id == ctx.session_via,
      holder_kind: row.holder_kind,
      display_name: row.display_name,
      storage: holder_storage(actor.instance, row),
      code: install_code(row),
      path: install_path(actor.instance, row)
    }
  end

  @doc """
  Every installation of the CYFR app on this server's device list of a
  person who is in this CYFR now (`Sanctum.Caller.stands?/2`), whoever's
  and in whichever athanor, oldest first, for the platform administrator
  alone (`:platform_admin_required` to anyone else, before anything is
  read): each with its id, its person's id and the name they hold here
  (nil for none), its code, when it was allowed, and the path its
  connection takes now (`Sanctum.Link.path/2`). A removed or blocked
  person's installation, which stays on the list for a fresh hello, is
  not among them; a standing that cannot be read answers `:unavailable`.
  """
  @spec installs(Context.t()) :: {:ok, [map()]} | {:error, refusal()}
  def installs(%Context{platform_admin: true, instance: instance}) do
    with {:ok, rows} <- Arca.PairedClients.installs(Prima.Actor.system(instance)),
         {:ok, rows} <- of_people_in(instance, rows) do
      names =
        rows |> Enum.map(& &1.user_id) |> Enum.uniq() |> Map.new(&{&1, held_name(instance, &1)})

      {:ok,
       Enum.map(rows, fn row ->
         %{
           client_id: row.id,
           user_id: row.user_id,
           name: names[row.user_id],
           code: install_code(row),
           paired_at: row.inserted_at,
           path: install_path(instance, row)
         }
       end)}
    else
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  def installs(%Context{}), do: {:error, :platform_admin_required}

  # The installations whose person is in this CYFR now, each person's
  # standing read once.
  defp of_people_in(instance, rows) do
    rows
    |> Enum.map(& &1.user_id)
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, MapSet.new()}, fn user_id, {:ok, in_now} ->
      case Sanctum.Caller.stands?(instance, user_id) do
        {:ok, true} -> {:cont, {:ok, MapSet.put(in_now, user_id)}}
        {:ok, false} -> {:cont, {:ok, in_now}}
        {:error, :unavailable} -> {:halt, {:error, :unavailable}}
      end
    end)
    |> case do
      {:ok, in_now} -> {:ok, Enum.filter(rows, &MapSet.member?(in_now, &1.user_id))}
      {:error, :unavailable} -> {:error, :unavailable}
    end
  end

  defp held_name(instance, user_id) do
    case Sanctum.Tenancy.Users.get(instance, user_id) do
      {:ok, %{namespace: name}} when is_binary(name) and name != "" -> name
      _unnamed -> nil
    end
  end

  # An installation is shown by its code, as it shows it beside its
  # request (`Sanctum.Link.code/1`); no other client has one.
  defp install_code(%{source_kind: "install", source_id: peer}), do: Sanctum.Link.code(peer).code
  defp install_code(_client), do: nil

  # The path an active installation's connection takes now, as the link
  # service last reported it; a removed one has none.
  defp install_path(instance, %{source_kind: "install", standing: "active", source_id: peer}),
    do: Sanctum.Link.path(instance, peer)

  defp install_path(_instance, _client), do: nil

  # What a protected device last reported of its disks within the last
  # minute (`Sanctum.DeviceUnlock.storage/3`), unknown when it reported
  # nothing; a passkey reports nothing at all.
  defp holder_storage(_instance, %{holder_kind: nil}), do: nil

  defp holder_storage(instance, row),
    do: Sanctum.DeviceUnlock.storage(instance, row.athanor_id, row.id)

  # ---------------------------------------------------------------------------
  # Proofs
  # ---------------------------------------------------------------------------

  # The proof as the glass or the channel sends it, its JSON map
  # (`Prima.DeviceCert.Proof.decode/1`, which refuses anything else).
  defp read_proof(proof) do
    case Proof.decode(proof) do
      {:ok, proof} -> {:ok, proof}
      {:error, _malformed} -> {:error, :proof_refused}
    end
  end

  # A challenge this home issued expires at most one lifetime from now: one
  # that expires later was not issued here.
  defp issued_window(%Proof{challenge: %Challenge{expires_at: expires_at}}, now) do
    if expires_at <= now + Challenge.lifetime_ms(), do: :ok, else: {:error, :proof_refused}
  end

  defp verified(:ok), do: :ok
  defp verified({:error, _refused}), do: {:error, :proof_refused}

  # ---------------------------------------------------------------------------
  # The context
  # ---------------------------------------------------------------------------

  # A person, signed in, working in an athanor.
  defp person_focused(%Context{authenticated: true, user_id: u, athanor_id: a})
       when is_binary(u) and u != "" and is_binary(a) and a != "",
       do: :ok

  defp person_focused(%Context{authenticated: true, user_id: u})
       when is_binary(u) and u != "",
       do: {:error, :missing_tenant}

  defp person_focused(%Context{}), do: {:error, :unauthenticated}

  # ---------------------------------------------------------------------------
  # After a declared restore
  # ---------------------------------------------------------------------------

  @doc """
  The person's restore checklist, which the system layer draws: every API
  key and webhook they created that a declared restore holds suspended,
  each re-enabled by its own operation (`key.reenable`,
  `webhook.reenable`) under a fresh confirmation, and with them every
  vault entry to rotate in their athanor
  (`Arca.SecurityTransitions.restore_checklist/2`). `{:ok, nil}` while no
  key or webhook of theirs is suspended and no vault entry of theirs
  waits to be rotated: only a declared restore suspends one or marks one
  so (`Arca.StatusTransitions`).

  A platform administrator's names besides, once, the last restore
  (`people`, its id): the backup's door admits everyone it admitted, so
  people blocked or removed after the backup are in again, which the
  administrator is told until they put it away (`put_away_people/2`).
  """
  @spec restore_checklist(Context.t()) ::
          {:ok, map() | nil} | {:error, :unauthenticated | :unavailable}
  def restore_checklist(%Context{instance: instance, user_id: user_id} = ctx)
      when is_binary(user_id) and user_id != "" do
    with {:ok, list} <-
           Arca.SecurityTransitions.restore_checklist(Prima.Actor.system(instance), user_id),
         {:ok, people} <- people_notice(ctx) do
      case Map.put(list, :people, people) do
        %{api_keys: [], webhooks: [], vault_entries: [], people: nil} -> {:ok, nil}
        list -> {:ok, list}
      end
    else
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  def restore_checklist(%Context{}), do: {:error, :unauthenticated}

  @doc """
  The platform administrator puts away what their checklist says of the
  restore `restore_id` (`restore_checklist/1`'s `people`): it is said no
  more to them.
  """
  @spec put_away_people(Context.t(), String.t()) :: :ok | {:error, :unavailable}
  def put_away_people(%Context{instance: instance, user_id: user_id, platform_admin: true}, id)
      when is_binary(user_id) and is_binary(id) do
    with {:ok, user} <- Sanctum.Tenancy.Users.get(instance, user_id),
         {:ok, _user} <- Sanctum.Tenancy.Users.put_prefs(instance, user, %{@people_seen => id}) do
      :ok
    else
      _unanswered -> {:error, :unavailable}
    end
  end

  def put_away_people(%Context{}, _id), do: {:error, :unavailable}

  # The last restore, for a platform administrator who has not put it away.
  defp people_notice(%Context{instance: instance, user_id: user_id, platform_admin: true}) do
    with {:ok, restore_id} when is_binary(restore_id) <-
           Arca.SecurityTransitions.last_restore(Prima.Actor.system(instance)),
         {:ok, user} <- Sanctum.Tenancy.Users.get(instance, user_id) do
      if Sanctum.Tenancy.Users.prefs(user)[@people_seen] == restore_id,
        do: {:ok, nil},
        else: {:ok, restore_id}
    else
      {:ok, nil} -> {:ok, nil}
      {:error, _unanswered} = refusal -> refusal
    end
  end

  defp people_notice(%Context{}), do: {:ok, nil}

  # ---------------------------------------------------------------------------
  # The action table
  # ---------------------------------------------------------------------------

  @doc "Every action the table names, sorted."
  @spec actions() :: [action()]
  def actions, do: @table |> Map.keys() |> Enum.sort()

  @doc """
  Whether the table names `action` a sensitive change, one that needs a
  fresh confirmation for every person, rather than the session alone.
  """
  @spec sensitive?(action()) :: boolean()
  def sensitive?(action) when is_map_key(@table, action),
    do: Map.fetch!(@table, action) in [:fresh, :administrators]

  @doc """
  Whether the table names `action` the platform administrator's: a fresh
  confirmation that stands only while the person who gives it can still
  act as one, read as it is consumed (`Sanctum.Consent.Authz`).
  """
  @spec administrators_only?(action()) :: boolean()
  def administrators_only?(action) when is_map_key(@table, action),
    do: Map.fetch!(@table, action) == :administrators

  @doc """
  Whether the client behind `ctx` has a person behind it who can give a
  proof, on the external plane and authenticated: a
  browser session (`:session`) that names its person and no paired client,
  or a paired device (`:device`) that names its person and a paired
  client that stands (`Sanctum.DeviceCerts.client_standing/1`, read from
  the store). Every other context — a key, a guest body, a tincture, a
  webhook, a schedule, the system — `false`.
  """
  @spec can_confirm?(Context.t()) :: boolean()
  def can_confirm?(%Context{plane: :external, authenticated: true} = ctx) do
    case ctx do
      %Context{auth_method: :session, client_id: nil} ->
        person?(ctx.user_id)

      %Context{auth_method: :device, client_id: client_id} when is_binary(client_id) ->
        person?(ctx.user_id) and DeviceCerts.client_standing(ctx) == :ok

      %Context{} ->
        false
    end
  end

  def can_confirm?(%Context{}), do: false

  defp person?(user_id), do: is_binary(user_id) and user_id != ""
end
