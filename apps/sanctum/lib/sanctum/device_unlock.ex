# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.DeviceUnlock do
  @moduledoc """
  A protected device: a device of a person's account whose key a local
  unlock guards, a TPM chip sealing it under a PIN or a passphrase-wrapped
  file. It is admitted here by its hello, unlocks into a browser session,
  and locks that session again. Every unlock and lock proof is
  `Prima.DeviceCert.Proof` over a challenge this CYFR's opening holds
  (`Sanctum.CyfrCache`) and consumes at most once
  (`tests/fixtures/device_unlock.json`). A challenge a member does not hold
  (a cache lost, another member's or an ended opening's) is refused and
  asked again, never skipped. Every fresh challenge expires 60 seconds
  after the database's clock read when it was issued, and is refused at
  that instant. The PIN or passphrase never reaches this CYFR.

  ## The hello

  A device's first connection here (`ARCHITECTURE.md` §9.3) names the key
  it holds (`kid`), the account it is a key of (`identifier`), what holds
  the key (`holder_kind`) and the name it shows (`display_name`), each in
  `Prima.Device`'s grammar, and, when it comes with one, the capability
  that admits it: the setup token, held as its digest, or an invitation's code,
  held as its hash (`Sanctum.Invitations.code_hash/1`) and redeemed at the
  answer as a browser's redemption is, every refusal of the code
  `:invitation_invalid` and the invitation left unspent. A code is taken
  on the tunnel entry through a peer, whose installation the redemption
  lists when it stands on no install row, and at the browser address (the
  `:proxy` entry), where the same code admits the same person through a
  browser and the redemption lists no installation. On the loopback
  entry, or on the tunnel with no peer, a hello under an invitation's
  code is refused `:invitation_invalid` before anything is held, whatever
  the code is.
  `hello/6` answers a `sign_in` request (`Prima.SignIn`) bound to the
  channel that asked, by the client id it reserved for the device, and
  held for the key, holder and name the hello named, at the channel's
  entry (`Sanctum.SignIn.request/4`); a setup token that does not open
  setup now (`Sanctum.Newcomer.setup_open/2`) is refused before anything
  is held.
  The device signs the request's digest after its local unlock, and
  `admit/3` takes the answer at the same entry: `Sanctum.SignIn.answer/4` spends the request
  and verifies the answer against the account's log, by the key the hello
  named, then admits the person: a new one under the capability or the
  door (`Sanctum.Newcomer.admit/4`), one this CYFR holds by the door's
  verdict. Through a key whose install row a declared restore suspended,
  the person that row is of comes back with no code, and that row is made
  active again in the pairing's transaction (`Sanctum.Link`'s reach). The
  device is paired in the same transaction as a new person's
  admission, right after the door's verdict for a person this CYFR holds
  (`pair/5`): the paired client, a key of the account at the head the
  answer was verified under, with the holder and name its hello reported,
  and its first certificate
  (`Sanctum.DeviceCerts.issue/5`), at the channel's entry, under the
  issuance fence. A device
  whose key already stands here as an active client of the person is
  answered a new certificate for that client instead, so a hello asked
  again pairs nothing twice, and two at once pair it once. A device whose
  person removed it here (a client of that key is `removed`,
  `Sanctum.Pairing.remove/2`) is refused `:removed_here` and paired by
  nothing, until they allow it again (`Sanctum.Pairing.allow_again/2`). A capability that admits
  nobody writes nothing. `admit/3` answers the paired client's id, its certificate and
  its standing; from then on the device connects with that certificate
  (`Sanctum.DeviceCerts`).

  ## Unlock and lock

  Through the device channel only (`auth_method: :device`):
  `unlock/2` with no proof answers an `unlock` challenge reserving one
  session id, and reserves that session as a row no token loads, expiring
  with the challenge (`Arca.SessionStorage.reserve_client_session/2`),
  from the moment the id leaves this CYFR; with the proof over it, while
  that row still stands, a 32-byte single-use ticket, held 60 seconds with
  the reserved session, the client and the issuance expectation the
  channel's context read, and the row carried to the ticket's deadline.
  Every challenge names the address of the channel's entry as its home,
  and the reserved row records that address. The ticket holds the
  channel's exact entry: `redeem/2`, the browser's exchange, spends it
  once, refuses it at any other entry, and activates that row (`Sanctum.Session.create_unlocked/2`) in the issuance
  transaction that rereads the person, athanor, client and certificate the
  expectation names, under the client's lock and then the row's. The
  ticket is bearer authority for this brief exchange alone; a ticket this
  member's cache no longer holds redeems nothing.

  The session expires 60 seconds after the database's clock, never past
  the certificate, and only the device channel's standing check moves it
  (`slide/2`); a browser's sliding refresh never does, and nothing revives
  an expired one. `lock/2` takes the `lock` proof the device signed at
  unlock for exactly that session: it needs no freshness, deletes that
  session's row, reserved or active, under the client's lock, and a
  repeat answers the same and ends nothing else. A redemption after it
  finds no reservation and refuses, so no cookie escapes a lock, whatever
  a cache holds. `closed/4` is the channel's end: its sessions and
  reservations go with it. A channel that dies without closing leaves
  them to their expiry.

  A device confirms a pending change by answering this CYFR's `confirm`
  request over its channel (`Sanctum.Providers.Confirmation`).
  """

  require Logger

  alias Prima.DeviceCert.{Challenge, Proof}
  alias Prima.Identity.{Encoding, Key}
  alias Sanctum.Context

  @ticket_bytes 32
  @lifetime_ms 60_000
  @landing_ms 5 * 60_000

  @typedoc """
  What a hello names (the module doc): the device's key, the account it is
  a key of, what holds the key and the name it shows, and the capability
  a new person comes in under, when it brings one.
  """
  @type hello :: %{
          required(:kid) => String.t(),
          required(:identifier) => String.t(),
          required(:holder_kind) => String.t(),
          required(:display_name) => String.t(),
          optional(:admission) => {:setup, String.t()} | {:invitation, String.t()} | nil
        }

  @typedoc """
  The device a hello pairs (`pair/5`): the client id the channel reserved
  for it, what holds its key, the name it shows, the entry its channel
  came in by, whose address its certificate is issued for, and its tunnel
  peer there, whose install row its certificate records
  (`Sanctum.Link.installed/3`).
  """
  @type device :: %{
          client_id: String.t(),
          holder_kind: String.t(),
          display_name: String.t(),
          entry: Sanctum.entry() | nil,
          peer: Sanctum.ClientIp.peer() | nil
        }

  @typedoc "What `admit/2` answers: the paired client, its certificate and its standing."
  @type admitted :: %{
          client_id: String.t(),
          certificate: Prima.DeviceCert.t(),
          standing: %{client_id: String.t(), athanor: String.t(), expires_at: pos_integer()}
        }

  @doc "How long a ticket and a fresh challenge live, and a session lasts unslid, in ms."
  @spec lifetime_ms() :: pos_integer()
  def lifetime_ms, do: @lifetime_ms

  # ===========================================================================
  # The hello
  # ===========================================================================

  @doc """
  Answer a device's hello on the channel that reserved `client_id` for it,
  at the channel's `entry`, through its tunnel `peer` there or none, from
  `source`, the address it connects from, with a `sign_in` request held
  for that channel and the hello's key (the module doc). At the browser
  address a hello is a sign-in begun from `source` as a page's is, in the
  one bound on starts (`Sanctum.SignIn.request/4`). Refusals:
  `:setup_closed` (a setup token that does not open setup now),
  `:invitation_invalid` (an invitation's code on the loopback entry, or on
  the tunnel with no peer), `:sign_ins_from_here`,
  `{:invalid_argument, sentence}`, `:unavailable`.
  """
  @spec hello(
          Prima.Instance.t(),
          String.t(),
          hello(),
          Sanctum.entry() | nil,
          Sanctum.ClientIp.peer() | nil,
          term()
        ) ::
          {:ok, Prima.SignIn.t()} | {:error, term()}
  def hello(instance, client_id, hello, entry, peer \\ nil, source \\ nil)

  def hello(
        %Prima.Instance{} = instance,
        "pcl_" <> _ = client_id,
        %{kid: kid, identifier: identifier, holder_kind: holder_kind, display_name: name} = hello,
        entry,
        peer,
        source
      ) do
    with :ok <- named(kid, identifier, holder_kind, name),
         {:ok, admission} <- admission(instance, Map.get(hello, :admission), entry, peer),
         {:ok, %{request: request}} <-
           Sanctum.SignIn.request(instance, :sign_in, {:channel, client_id},
             identifier: identifier,
             kid: kid,
             holder_kind: holder_kind,
             display_name: name,
             admission: admission,
             entry: entry,
             source: if(entry == :proxy, do: source)
           ) do
      {:ok, request}
    end
  end

  def hello(%Prima.Instance{}, _client_id, _hello, _entry, _peer, _source), do: unnamed()

  defp named(kid, identifier, holder_kind, name) do
    if Encoding.digest?(kid) and Encoding.identifier?(identifier) and
         holder_kind in Prima.Device.holder_kinds() and Prima.Device.display_name?(name),
       do: :ok,
       else: unnamed()
  end

  defp unnamed,
    do:
      {:error, {:invalid_argument, "A hello names its key, its account, its holder and its name"}}

  # A capability that admits nobody refuses here, before anything is held.
  defp admission(_instance, nil, _entry, _peer), do: {:ok, nil}

  defp admission(instance, {:setup, token} = admission, _entry, _peer) do
    with :ok <- Sanctum.Newcomer.setup_open(instance, token), do: {:ok, admission}
  end

  # An invitation comes to a device through its installation, on the
  # tunnel through a peer, or at this CYFR's browser address, where the
  # same code admits the same person through a browser. The code is held
  # as its hash alone, as a browser's sign-in request holds it; whether it
  # admits anyone is the answer's to decide.
  defp admission(_instance, {:invitation, code}, entry, peer)
       when entry == :proxy or (entry == :tunnel and is_binary(peer)) do
    with {:ok, hash} <- Sanctum.Invitations.code_hash(code), do: {:ok, {:invitation, hash}}
  end

  defp admission(_instance, {:invitation, _code}, _entry, _peer),
    do: {:error, :invitation_invalid}

  defp admission(_instance, _other, _entry, _peer),
    do:
      {:error,
       {:invalid_argument, "A hello comes with the setup token, an invitation's code or none"}}

  @doc """
  Take the device's answer to the request its hello was answered, on the
  channel that reserved `client_id`, at its `entry`, through the tunnel
  peer `peer` on the tunnel entry (the module doc):
  admit the person,
  pair the device and issue its first certificate. Answers
  `t:admitted/0`. Refusals: `Sanctum.SignIn.answer/4`'s, among them
  `:answer_refused`, `:identity_stale`, `:identity_gone`, `:stale_head`,
  `{:door, reason}`, `:setup_closed`, and
  `:unavailable`; and `:removed_here` for a device its person removed
  from this CYFR.
  """
  @spec admit(
          Prima.Instance.t(),
          String.t(),
          Prima.SignIn.DeviceAnswer.t() | map(),
          Sanctum.entry() | nil,
          Sanctum.ClientIp.peer() | nil
        ) :: {:ok, admitted()} | {:error, term()}
  def admit(instance, "pcl_" <> _ = client_id, answer, entry, peer) do
    with {:ok, answer} <- device_answer(answer),
         {:ok, %{purpose: :sign_in, user: user, kid: kid} = signed} <-
           Sanctum.SignIn.answer(instance, answer, {:channel, client_id},
             entry: entry,
             peer: peer
           ),
         {:ok, admitted} <- paired(instance, user.id, kid) do
      landing(instance, admitted.client_id, signed[:invited_to])
      {:ok, admitted}
    end
  end

  def admit(_instance, _client_id, _answer, _entry, _peer), do: {:error, :answer_refused}

  # The chat the invitation a device came in by names, kept for the first
  # session its next unlock opens, which lands there where the person sits
  # (`redeem/4`), as a browser's sign-in by that invitation lands. The
  # unlock follows the admission at once.
  defp landing(_instance, _client_id, nil), do: :ok

  defp landing(instance, client_id, thread_id),
    do: Sanctum.CyfrCache.put(instance, {:device_landing, client_id}, thread_id, @landing_ms)

  defp device_answer(%Prima.SignIn.DeviceAnswer{} = answer), do: {:ok, answer}

  defp device_answer(map) do
    case Prima.SignIn.DeviceAnswer.decode(map) do
      {:ok, answer} -> {:ok, answer}
      {:error, _malformed} -> {:error, :answer_refused}
    end
  end

  @doc false
  # Inside a new person's admission (`Sanctum.Newcomer.admit/4`), inside
  # the redemption of the invitation a person this CYFR holds came with,
  # or right after the door admitted them (`Sanctum.SignIn`):
  # the device `key` of `person`'s account, verified at `head`, paired in
  # the person's athanor under the client id the channel reserved, with
  # the holder and name its hello reported (`t:device/0`), and its first
  # certificate, in one transaction; or, where the key already stands as
  # an active client of theirs there, a new certificate for that client;
  # or, where a client of theirs of that key there is removed, nothing,
  # refused `:removed_here`. Each is decided under the person's lock
  # (`Arca.PairedClients.enroll/3`), so two hellos of one key pair it once.
  @spec pair(Prima.Instance.t(), map(), device(), Key.t(), String.t()) :: :ok | {:error, term()}
  def pair(
        instance,
        %{id: user_id},
        %{
          client_id: client_id,
          holder_kind: holder_kind,
          display_name: display_name,
          entry: entry,
          peer: peer
        },
        %Key{kind: :device, kid: kid, pub: pub},
        head
      ) do
    with {:ok, athanor_id} <- athanor(instance, user_id) do
      actor = Prima.Actor.in_athanor(instance, athanor_id)

      # The decision is the enrollment's, under the person's lock: a
      # removed client of the key refuses, an active one is issued a new
      # certificate, and with neither the device is paired.
      actor
      |> Arca.PairedClients.enroll(
        %{
          id: client_id,
          user_id: user_id,
          source_kind: "device_cert",
          source_id: client_id,
          device_public_key: pub,
          holder_kind: holder_kind,
          display_name: display_name,
          kid: kid,
          head: head
        },
        also: fn client ->
          with :ok <- returned(actor, user_id, entry, peer) do
            Sanctum.DeviceCerts.issue(
              instance,
              client,
              head,
              entry,
              Sanctum.Link.installed(instance, entry, peer)
            )
          end
        end
      )
      |> issued()
    end
  end

  # Through the tunnel, the install row a declared restore suspended for
  # the peer's key, the person's own, is made active again in the
  # pairing's transaction, before its certificate records the install
  # (`Arca.PairedClients.return_install/3`): the person came back by it
  # (`Sanctum.SignIn`). Any other key's pairing changes nothing here: its
  # way in was decided before.
  defp returned(actor, user_id, :tunnel, peer) when is_binary(peer) do
    {:ok, _returned} =
      Arca.PairedClients.return_install(actor, user_id, Base.decode16!(peer, case: :lower))

    :ok
  end

  defp returned(_actor, _user_id, _entry, _peer), do: :ok

  # The enrollment's own refusals in the hello's vocabulary. A member that
  # lost its slot is a pause, as `Sanctum.DeviceCerts.issue/5` says it, for
  # a first hello and a returning one alike: the device retries, its key
  # never refused.
  defp issued({:ok, _issued}), do: :ok
  defp issued({:error, :removed}), do: {:error, :removed_here}
  defp issued({:error, :not_owner}), do: {:error, :unavailable}
  defp issued({:error, :conflict}), do: {:error, :answer_refused}
  defp issued({:error, :database_error}), do: {:error, :unavailable}
  defp issued({:error, {:invalid, _errors}}), do: {:error, :unavailable}
  defp issued({:error, reason}), do: {:error, reason}

  defp athanor(instance, user_id) do
    case Arca.Athanors.get_by_owner(Prima.Actor.system(instance), user_id) do
      {:ok, %{id: athanor_id}} -> {:ok, athanor_id}
      {:error, :not_found} -> {:error, :not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The person's active device client in the athanor that is this key.
  defp standing_client(actor, user_id, kid) do
    case Arca.PairedClients.list(actor, user_id: user_id, standing: :active) do
      {:ok, rows} ->
        {:ok, Enum.find(rows, &(&1.source_kind == "device_cert" and &1.kid == kid))}

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # The client the hello paired, by its key, and its newest certificate,
  # as recorded and signed.
  defp paired(instance, user_id, kid) do
    with {:ok, athanor_id} <- athanor(instance, user_id),
         actor = Prima.Actor.in_athanor(instance, athanor_id),
         {:ok, %{} = client} <- standing_client(actor, user_id, kid),
         {:ok, %{certificate: bytes}} <- Arca.DeviceCertificates.current(actor, client.id),
         {:ok, map} <- Jason.decode(bytes),
         {:ok, certificate} <- Prima.DeviceCert.decode(map) do
      {:ok,
       %{
         client_id: client.id,
         certificate: certificate,
         standing: %{
           client_id: client.id,
           athanor: athanor_id,
           expires_at: certificate.expires_at
         }
       }}
    else
      {:ok, nil} -> {:error, :unavailable}
      {:error, reason} when reason in [:not_standing, :unavailable] -> {:error, reason}
      _damaged_or_unanswered -> {:error, :unavailable}
    end
  end

  # ===========================================================================
  # Unlock, redemption and lock
  # ===========================================================================

  @doc """
  The device channel's unlock (the module doc): without a proof an
  `unlock` challenge reserving one session id, `%{challenge}`; with
  `"proof"` alone, `%{ticket, session_id, expires_at}`, the ticket's
  deadline in ms. Refusals: `:not_a_device`, `:no_holder`,
  `:proof_refused` (a proof at another entry than its challenge's among
  them), `:session_retired` (a lock or the channel's end retired
  the reserved session before the proof), `:invalid_request`,
  `:not_standing` and `:unavailable`.
  """
  @spec unlock(Context.t(), map()) :: {:ok, map()} | {:error, atom()}
  def unlock(%Context{} = ctx, args) when is_map(args) do
    with {:ok, client} <- holder(ctx) do
      case args do
        empty when map_size(empty) == 0 -> unlock_challenge(ctx, client)
        %{"proof" => proof} when map_size(args) == 1 -> ticket(ctx, proof)
        _other -> {:error, :invalid_request}
      end
    end
  end

  def unlock(_ctx, _args), do: {:error, :invalid_request}

  # The session id leaves this home in the challenge, so its reservation
  # stands from that moment: a lock the device signs over the id before
  # its unlock proof arrives deletes the row, and the proof then finds none.
  defp unlock_challenge(ctx, client) do
    with {:ok, via} <- via(ctx),
         {:ok, now} <- db_now_ms(),
         {:ok, challenge} <-
           fresh(:unlock, ctx, client, now, session_id: Prima.UUID7.generate_id("ses")),
         :ok <- reserve(ctx, via, challenge.session_id, challenge.expires_at) do
      hold(
        ctx.instance,
        {:device_unlock, ctx.client_id},
        challenge,
        %{challenge: challenge, entry: ctx.entry, via: via},
        now
      )

      {:ok, %{challenge: challenge}}
    end
  end

  defp ticket(ctx, proof) do
    with {:ok, held} <- take_proven(ctx.instance, {:device_unlock, ctx.client_id}, proof),
         :ok <- answered_at(held, ctx.entry),
         {:ok, via} <- via(ctx),
         :ok <- same_via(held, via),
         {:ok, expectation} <- Sanctum.Issuance.expectation(ctx, []),
         {:ok, now} <- db_now_ms(),
         session_id = held.challenge.session_id,
         :ok <- still_reserved(ctx, session_id, now + @lifetime_ms) do
      ticket = :crypto.strong_rand_bytes(@ticket_bytes)

      Sanctum.CyfrCache.put(
        ctx.instance,
        {:device_ticket, ticket_digest(ticket)},
        %{
          session_id: session_id,
          client_id: ctx.client_id,
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          email: ctx.email,
          entry: ctx.entry,
          via: via,
          expectation: expectation,
          deadline: ctx.credential_deadline
        }
        |> Prima.MapUtil.put_present(:invited_to, landed(ctx.instance, ctx.client_id)),
        @lifetime_ms
      )

      {:ok,
       %{
         ticket: Encoding.b64(ticket),
         session_id: session_id,
         expires_at: now + @lifetime_ms
       }}
    end
  end

  # The chat the device's admission kept for its first session (landing/3),
  # taken by that session's ticket alone.
  defp landed(instance, client_id) do
    case Sanctum.CyfrCache.take(instance, {:device_landing, client_id}) do
      {:ok, thread_id} -> thread_id
      :miss -> nil
    end
  end

  # A proof is taken at the entry its challenge was issued at, whose
  # address the reservation holds, so the ticket's entry and the session
  # it activates name one address.
  defp answered_at(%{entry: entry}, entry) when entry in [:loopback, :proxy, :tunnel], do: :ok
  defp answered_at(_held, _entry), do: {:error, :proof_refused}

  # The installation the unlock comes through (`Sanctum.Link.via/3`): the
  # session it reserves is good through that one alone, and a tunnel peer
  # on no install row unlocks nothing.
  defp via(%Context{} = ctx) do
    case Sanctum.Link.via(ctx.instance, ctx.entry, ctx.peer) do
      :none -> {:error, :not_standing}
      via -> {:ok, via}
    end
  end

  # A proof, and a ticket, are taken through the installation the
  # challenge was asked through, as at its entry.
  defp same_via(%{via: via}, via), do: :ok
  defp same_via(_held, _via), do: {:error, :proof_refused}

  # The session the challenge names, reserved as a row no token loads and
  # expiring with the challenge: what a lock retires.
  defp reserve(ctx, via, session_id, expires_at_ms) do
    case Arca.SessionStorage.reserve_client_session(ctx.instance, session_id, %{
           client_id: ctx.client_id,
           user_id: ctx.user_id,
           email: ctx.email,
           athanor_id: ctx.athanor_id,
           address: Sanctum.address(ctx.instance, ctx.entry),
           via: via,
           expires_at: DateTime.from_unix!(expires_at_ms, :millisecond)
         }) do
      :ok -> :ok
      {:error, :client_not_active} -> {:error, :not_standing}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  # The reservation the proof answers, still standing, carried to the
  # ticket's deadline; one a lock or the channel's end retired, or that
  # expired, issues no ticket.
  defp still_reserved(ctx, session_id, until_ms) do
    case Arca.SessionStorage.hold_client_reservation(
           ctx.instance,
           ctx.client_id,
           session_id,
           DateTime.from_unix!(until_ms, :millisecond)
         ) do
      :ok -> :ok
      {:error, :reservation_retired} -> {:error, :session_retired}
      {:error, _unanswered} -> {:error, :unavailable}
    end
  end

  @doc """
  Spend a ticket once, at the `entry` that redeems it, through the tunnel
  peer `peer` on the tunnel entry, and activate its session (the module
  doc): `%{token, expires_at, user_id}`, and `invited_to`, the chat the
  invitation the device came in by names, for its first session (where it
  lands, `PrismWeb.LoginLive.landing/3`). Refusals: `:invalid_ticket` (malformed,
  spent, expired, held by another member, minted on another entry or
  through another installation, which spends it too, or its reservation
  retired by a lock or the channel's end), `:not_standing`,
  `:stale_generation`, `:unauthenticated`, `:not_owner` and `:unavailable`.
  """
  @spec redeem(Prima.Instance.t(), term(), Sanctum.entry() | nil, Sanctum.ClientIp.peer() | nil) ::
          {:ok,
           %{
             required(:token) => String.t(),
             required(:expires_at) => DateTime.t(),
             required(:user_id) => String.t(),
             optional(:invited_to) => String.t()
           }}
          | {:error, atom()}
  def redeem(instance, ticket, entry, peer) do
    with {:ok, raw} <- ticket_bytes(ticket),
         digest = ticket_digest(raw),
         {:ok, held} <- take_ticket(instance, digest),
         :ok <- same_entry(held, entry),
         :ok <- redeemed_via(held, Sanctum.Link.via(instance, entry, peer)) do
      case Sanctum.Session.create_unlocked(instance, held) do
        {:ok, made} ->
          {:ok,
           made
           |> Map.put(:user_id, held.user_id)
           |> Prima.MapUtil.put_present(:invited_to, held[:invited_to])}

        {:error, :reservation_retired} ->
          {:error, :invalid_ticket}

        refusal ->
          refusal
      end
    end
  end

  defp ticket_bytes(ticket) do
    case Encoding.unb64(ticket, @ticket_bytes) do
      {:ok, raw} -> {:ok, raw}
      :error -> {:error, :invalid_ticket}
    end
  end

  defp take_ticket(instance, digest) do
    case Sanctum.CyfrCache.take(instance, {:device_ticket, digest}) do
      {:ok, held} -> {:ok, held}
      :miss -> {:error, :invalid_ticket}
    end
  end

  # A ticket is spent at the exact entry its channel came in by: one
  # minted on another listener, even one of the same address, redeems
  # nothing.
  defp same_entry(%{entry: held}, entry)
       when held in [:loopback, :proxy, :tunnel] and held == entry,
       do: :ok

  defp same_entry(_held, _entry), do: {:error, :invalid_ticket}

  defp redeemed_via(%{via: via}, via) when via != :none, do: :ok
  defp redeemed_via(_held, _via), do: {:error, :invalid_ticket}

  @doc """
  Retire the session a `lock` proof names (the module doc): `%{locked:
  true}`, also when the session is already gone. Refusals:
  `:not_a_device`, `:no_holder`, `:proof_refused`, `:invalid_request` and
  `:unavailable`.
  """
  @spec lock(Context.t(), map()) :: {:ok, %{locked: true}} | {:error, atom()}
  def lock(%Context{} = ctx, %{"proof" => proof} = args) when map_size(args) == 1 do
    with {:ok, client} <- holder(ctx),
         {:ok, presented} <- read_proof(proof),
         session_id when is_binary(session_id) <- presented.challenge.session_id || :refused,
         {:ok, held} <- lock_challenge(ctx, client, session_id),
         :ok <- verified(Proof.verify_lock(presented, held)),
         :ok <- retire(ctx.instance, ctx.user_id, ctx.client_id, [session_id]) do
      {:ok, %{locked: true}}
    else
      :refused -> {:error, :proof_refused}
      {:error, reason} -> {:error, reason}
    end
  end

  def lock(_ctx, _args), do: {:error, :invalid_request}

  defp lock_challenge(ctx, client, session_id) do
    with {:ok, home} <- Sanctum.SignIn.audience(ctx.instance, ctx.entry) do
      case Challenge.new(
             purpose: :lock,
             home: home,
             athanor: ctx.athanor_id,
             client_id: ctx.client_id,
             device_key: client.device_public_key,
             session_id: session_id
           ) do
        {:ok, challenge} -> {:ok, challenge}
        {:error, _malformed} -> {:error, :proof_refused}
      end
    end
  end

  @doc """
  The device channel's standing check: slide the sessions `session_ids`
  its unlocks created to 60 seconds past the database's clock, never past
  the certificate the channel stands under (`ctx.credential_deadline`).
  Answers the ids that still stand, active or reserved. A store that
  cannot answer, or a member that lost its slot, moves none.
  """
  @spec slide(Context.t(), [String.t()]) :: {:ok, [String.t()]} | {:error, :unavailable}
  def slide(%Context{auth_method: :device, client_id: client_id} = ctx, session_ids)
      when is_binary(client_id) and is_list(session_ids) do
    cap = ctx.credential_deadline || DateTime.utc_now()

    case session_ids do
      [] ->
        {:ok, []}

      ids ->
        case Arca.SessionStorage.slide_client_sessions(
               ctx.instance,
               client_id,
               ids,
               @lifetime_ms,
               cap
             ) do
          {:ok, standing} -> {:ok, standing}
          {:error, _unanswered_or_not_owner} -> {:error, :unavailable}
        end
    end
  end

  @doc """
  The device channel's end: its sessions and reservations go with it. A store that cannot answer leaves the sessions to their
  expiry.
  """
  @spec closed(Prima.Instance.t(), String.t(), String.t(), [String.t()]) :: :ok
  def closed(instance, user_id, client_id, session_ids)
      when is_binary(user_id) and is_binary(client_id) and is_list(session_ids) do
    case retire(instance, user_id, client_id, session_ids) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[Sanctum.DeviceUnlock] a closed channel's sessions are left to expire: " <>
            Prima.LoggerContext.shape(reason)
        )
    end
  end

  # The sessions' rows, reserved or active, under the client's lock, then
  # every memo of them.
  defp retire(_instance, _user_id, _client_id, []), do: :ok

  defp retire(instance, user_id, client_id, session_ids) do
    case Arca.SessionStorage.delete_client_sessions(instance, client_id, session_ids) do
      {:ok, []} ->
        :ok

      {:ok, hashes} ->
        Sanctum.Session.announce_revoked(instance, user_id, hashes, :signed_out)

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  # ===========================================================================
  # What a device reports of its disks
  # ===========================================================================

  @doc """
  Hold what the device `ctx` reports of its disks in its `capabilities`
  (`Prima.DeviceCert.Storage`) for 60 seconds, for its person's devices
  list (`storage/3`). Information, never an input to a decision. A report
  naming two states for one volume is `{:error, :contradictory}`.
  """
  @spec report_storage(Context.t(), [String.t()]) :: :ok | {:error, :contradictory}
  def report_storage(%Context{auth_method: :device} = ctx, names) when is_list(names) do
    with {:ok, storage} <- Prima.DeviceCert.Storage.read(names) do
      Sanctum.CyfrCache.put(
        ctx.instance,
        {:device_storage, ctx.athanor_id, ctx.client_id},
        storage,
        @lifetime_ms
      )
    end
  end

  @doc """
  What the client `client_id` of the athanor `athanor_id` last reported
  of its disks, within the last 60 seconds: `%{root, data}`, each
  `:encrypted`, `:unencrypted` or `:unknown`; both unknown when it has
  reported nothing since.
  """
  @spec storage(Prima.Instance.t(), String.t(), String.t()) :: Prima.DeviceCert.Storage.t()
  def storage(instance, athanor_id, client_id) do
    case Sanctum.CyfrCache.get(instance, {:device_storage, athanor_id, client_id}) do
      {:ok, %{root: _, data: _} = storage} -> storage
      _none -> %{root: :unknown, data: :unknown}
    end
  end

  # ===========================================================================
  # Challenges
  # ===========================================================================

  # A protected device's own client row, as its channel's context names
  # it: a device client, which only a hello pairs.
  defp holder(%Context{auth_method: :device, authenticated: true} = ctx)
       when is_binary(ctx.client_id) and is_binary(ctx.athanor_id) do
    case Arca.PairedClients.list(Context.actor(ctx), user_id: ctx.user_id, standing: :active) do
      {:ok, rows} ->
        case Enum.find(rows, &(&1.id == ctx.client_id)) do
          %{source_kind: "device_cert"} = client -> {:ok, client}
          %{} -> {:error, :no_holder}
          nil -> {:error, :not_standing}
        end

      {:error, _unanswered} ->
        {:error, :unavailable}
    end
  end

  defp holder(%Context{}), do: {:error, :not_a_device}

  defp fresh(purpose, ctx, client, now, fields) do
    with {:ok, home} <- Sanctum.SignIn.audience(ctx.instance, ctx.entry) do
      case Challenge.new(
             [
               purpose: purpose,
               home: home,
               athanor: ctx.athanor_id,
               client_id: ctx.client_id,
               device_key: client.device_public_key,
               nonce: :crypto.strong_rand_bytes(Challenge.nonce_bytes()),
               now: now
             ] ++ fields
           ) do
        {:ok, challenge} -> {:ok, challenge}
        {:error, _malformed} -> {:error, :unavailable}
      end
    end
  end

  # Held under its nonce, beside what the home reads back with it, until
  # its expiry.
  defp hold(instance, scope, challenge, held, now) do
    Sanctum.CyfrCache.put(
      instance,
      {scope, challenge.nonce},
      held,
      max(challenge.expires_at - now, 1)
    )
  end

  # The held challenge a proof's nonce names, taken once whatever the
  # verdict, and the proof verified over it on the database's clock.
  defp take_proven(instance, scope, proof) do
    with {:ok, presented} <- read_proof(proof),
         nonce when is_binary(nonce) <- presented.challenge.nonce || :refused,
         {:ok, now} <- db_now_ms() do
      held =
        case Sanctum.CyfrCache.take(instance, {scope, nonce}) do
          {:ok, held} -> held
          :miss -> nil
        end

      with :ok <- verified(Proof.verify(presented, held && held.challenge, now)),
           do: {:ok, held}
    else
      :refused -> {:error, :proof_refused}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_proof(proof) do
    case Proof.decode(proof) do
      {:ok, proof} -> {:ok, proof}
      {:error, _malformed} -> {:error, :proof_refused}
    end
  end

  defp verified(:ok), do: :ok
  defp verified({:error, _refused}), do: {:error, :proof_refused}

  defp ticket_digest(ticket), do: :crypto.hash(:sha256, ticket)

  defp db_now_ms do
    {:ok, DateTime.to_unix(Arca.ServerMetaStorage.now!(), :millisecond)}
  rescue
    _unanswered -> {:error, :unavailable}
  end
end
