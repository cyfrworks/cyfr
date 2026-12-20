# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.DeviceChannel do
  @moduledoc """
  The device channel: a device's own socket, carrying the device
  protocol (`Prima.Device`) and nothing else.

  It is a raw WebSocket under `Phoenix.Socket.Transport`, one
  `cyfr-device/v1` JSON message per text frame with no channel envelope,
  so `tests/fixtures/device.json` is the wire. The endpoint mounts it at
  `/device` (`/device/websocket`), carrying the peer's address and the
  proxy headers and nothing else: it reads no session and no cookie, so a
  cookie the browser holds never chooses the person.

  ## The sequence

  The upgrade admits nothing. A device that is not yet a client here
  opens with `hello`, naming its key's kid, its account's identifier,
  what holds the key, the name it shows and, when it brings one, the
  setup token: only a connection that has sent
  nothing may. The channel reserves a paired-client id for it and asks
  `Sanctum.DeviceUnlock.hello/6`, which answers a `sign_in` request bound
  to this channel by that id, held for the key the hello named; the
  channel answers `sign_in_request`. While the request is out the channel
  takes `sign_in_answer` and nothing else, and waits until the request
  expires (a person may be typing a PIN), not the challenge's lifetime.
  The answer goes to `Sanctum.DeviceUnlock.admit/5`, which verifies it
  against the account's log, admits the person and pairs the device with
  its first certificate, and the channel answers `admitted`: the client
  id, the certificate and the client's standing. From then on the
  connection is as a fresh one is, bounded by the challenge's lifetime
  again: the device sends `connect` with its new certificate, and the
  exchange below follows. A second `hello`, a `hello` after a `connect`
  or `renew`, and a `sign_in_answer` with no hello held are refused as
  anything else before a proof is. A hello or an answer this CYFR refuses
  is answered `refused`, the refusal's class and its sentence, and the
  channel closes (Refusals).

  A device this CYFR holds as a client sends `connect`, naming its client
  id and the certificate it connects under, and the home answers a
  `challenge` for purpose `connect` (`Prima.DeviceCert.Challenge`) bound
  to the certificate's home and athanor, the client id and the device key
  that client's row stores for the kid the certificate names
  (`Sanctum.DeviceCerts.challenge_key/3`; a client this home does not hold
  is `unchallengeable`). The glass answers with a `proof`, which
  `Sanctum.DeviceCerts.verify_connect/4` decides with the connect and the
  challenge held for this connection: the challenge's home the address of
  the listener the channel came in by (a certificate issued at the other
  address connects nothing), the proof of possession of that device key,
  then the certificate, under this home's installation key, and the
  paired client's standing. Until a proof verifies, the channel takes
  `connect`, `renew` and `proof` and nothing else, a hello's exchange
  apart; the challenge's lifetime bounds how long it waits, from the
  upgrade and again from the challenge. A verified proof sets the client's context
  (`auth_method: :device`, its `client_id`), and the home answers
  `standing`: the client, its athanor and its certificate's expiry.

  Each discrete `intent` after that is checked first
  (`Sanctum.DeviceCerts.verify_request/2`: the certificate strictly
  unexpired on this home's clock, still one this home holds for the
  client, the account's head read within its bound, and the paired client
  and its person still standing, read anew), then its arguments are held
  to name no action, its operation naming it
  (`Prima.OperationName.call/2`), a second action refused
  `invalid_argument` with the channel kept, then it is dispatched through
  the gate under the client's context, one call id each, and answered with its `id` and exactly one of
  `result` or `error`. Nothing is dispatched on a validation the channel
  remembers.

  ## Streams

  The channel is the delivery owner of a stream its client opens. The
  intent `streams.open`, with `args` `{stream, subject?}` (the tincture
  data routes' stream-open shape), is checked like every intent and then
  admitted by the gate's stream entry (`Sanctum.Gate.open_stream/3`), which
  records it. An admitted open is answered `answer` with
  `result: {grant_id}`, then `grant`, naming the stream, its subject, the
  fields it forwards and when it ends; a refused one is answered with its
  `error`, and the channel stays open. Each fact of the granted topic
  (`Cyfr.Bus.granted_topic/2`) is forwarded as `event`, projected to the
  grant's fields, by a forwarder process per grant that ends with the
  channel. A connection holds at most 16 grants.

  A stream that declares a refresh (`Prima.Provider.Stream`'s `refresh`)
  answers its current state when it opens, and so after every reconnect,
  each open being a new admission: the refresh is read once the forwarder
  is subscribed, and each item follows the `grant` as an `event` whose
  payload, projected to the grant's fields, carries `"refresh": true`. A
  fact published while it is read arrives after it, so the glass may see
  an item twice and never misses one. A refresh that cannot be read is
  answered as an open whose forwarder cannot start.

  A stream ends, with `revoke` naming its grant:

    * at its deadline, which is never later than the certificate it was
      opened under; the channel stays open, and the glass opens it again;
    * on overflow: a channel whose mailbox holds more than 1,000 messages
      has fallen too far behind to deliver faithfully, and every grant is
      revoked rather than a fact dropped;
    * when its fact cannot be delivered because the store cannot vouch
      for the client now: that grant is revoked, never the fact dropped
      unannounced;
    * when the client's standing ends: each fact is delivered under a
      standing read within the freshness bound, a standing announcement
      about the person, heard from before the first stream's open reads
      the standing, reads it again at once, and so does every intent and
      ping. A refusal revokes each grant, then, when the client's
      standing ended, the client's own pairing (`revoke` naming no grant),
      then closes `4403`; an expired certificate revokes each grant and
      closes `4408`.

  An admitted open whose forwarder cannot start is answered with an
  `unavailable` error and its grant revoked; the channel stays open.

  ## Renewal

  A glass renews with `renew`, naming its client and the certificate that
  locates it, and the home answers a `challenge` for purpose `renew`,
  bound like a connect's. On a connection that has proven nothing yet —
  a glass whose certificate expired, or was signed under an installation
  key this home no longer holds — that certificate only locates the client: the proof must be
  made by the device key the paired-client row stores, and the client and
  its person must stand (`Sanctum.DeviceCerts.verify_connect/4`). The
  channel then invokes `pairing.renew` through the gate, under the
  client's context, and that one operation alone: no message the glass
  sends is dispatched under it. The replacement certificate is checked
  as every request's is before anything else is admitted, and the home
  answers `certificate` and `standing`. On a verified connection the glass
  renews the same way under the certificate it stands under, and keeps
  working under that one until the replacement verifies. A challenge is
  answered once: a replayed proof finds none held, and the renewal
  consumes its proof once more, durably (`Sanctum.Pairing.renew/2`). An
  ordinary intent naming `pairing.renew` is answered with the refusal of
  its handler, which takes only the renewal exchange's context.

  A proof goes to the verifier (`Sanctum.DeviceCerts`), whose first step
  reads the address's bound without counting, this server's and then the
  database's, before any signature is checked. A proof made by the key the
  named client's row stores is that client's, and counts only against
  the client's own budget: a connect only when it fails, a renewal every
  time. Any other proof is no one's, and counts against the address and
  the installation; connects and renewals count in separate bounds, so
  bad connects cannot starve renewals. So a flood of proofs naming a
  client never spends that client's budget. A spent bound closes with
  `1013`.

  ## Keeping the connection

  Once a proof verifies, the channel pings the glass every 30 seconds, so
  an idle glass's automatic pong keeps it inside the mount's 90-second
  read timeout (a browser cannot ping), and reads the client's standing
  again at each ping. The channel closes when the certificate it is
  bound to expires unrenewed, at that instant on this home's clock.

  ## A protected device's sessions

  A protected device (one whose key a local unlock guards,
  `Sanctum.DeviceUnlock`) unlocks with the intent `session.unlock`, which
  the gate decides like every intent. The channel keeps the session id
  each answered unlock reserved. The device sends its standing report,
  its `capabilities`, after its proof and every 30 seconds; each one it
  sends, once the certificate and the client's standing are read again,
  slides those sessions to 60 seconds past the database's clock, never
  past the certificate it stands under (`Sanctum.DeviceUnlock.slide/2`).
  Nothing else slides them: not the server's own ping, which a severed
  connection still answers until the mount's read timeout closes it, and
  no browser traffic. So a device that stops reporting leaves its
  sessions to end within 60 seconds of its last report. When the channel
  ends, closed by either side or refused, they end with it, with any
  ticket not yet redeemed (`Sanctum.DeviceUnlock.closed/4`).

  The report names the device's disks (`Prima.DeviceCert.Storage`): it is
  held for 60 seconds for its person's devices list, and a report naming
  two states for one volume is refused by its shape.

  ## Refusals

  Each refusal is one admission decision, recorded under the call id the
  channel assigned the message it refuses, on the external plane, under
  the client's identity once one is established and under none before,
  with its refusal class. A client's decision opens its call row
  with what was refused: the message's type and its field names, and an
  intent's argument names, never a value, so a hello's setup token and an
  answer's signature reach no row. A refusal of a
  hello or of its answer, by `Sanctum.DeviceUnlock.hello/6` or `admit/5`,
  is told first: `refused`, carrying the refusal's class and its sentence
  (`Prima.Refusal`'s), as an answer's `error` carries them; nothing else
  sends it. Then the socket closes with a WebSocket close code whose
  reason is that class (`Prima.Device.close_code/1`, which says what the
  glass does after each):

    * `malformed`, 4400 (`unauthenticated`) — a frame that does not decode
      as a `Prima.Device` message a glass sends: over 131,072 bytes
      (refused before it is read), not a text frame, not JSON, another
      version, a home's type, an unknown or missing field, or an intent
      carrying continuous data, refused by its shape before anything is
      dispatched.
    * `unproven`, 4401 (`unauthenticated`) — a refused or missing proof, a
      proof after its challenge expired, a second `connect`, a renewal
      refused, or anything but `connect`, `renew` and `proof` before a
      proof verified, a hello's exchange apart; a hello whose capability
      admits nobody (a setup token that is not this CYFR's) or that names
      no key, account, holder or name in the protocol's grammar; an answer
      refused, and a hello's request expired unanswered. An intent, a
      repeated confirmation among them, is answered first with its `id`
      and an `error` naming the class.
    * `standing_ended`, 4403 (`forbidden`) — the client's standing ended:
      its pairing revoked or removed, its person denied, or the athanor
      archived or not theirs; or a hello's person the door denies or whose
      account is closed, or whose device they removed from this CYFR
      (`removed_here`), which stays out until they allow it again.
    * `renew`, 4408 (`unauthenticated`) — the certificate expired
      unrenewed, or is not one this home holds now.
    * `try_again`, 1013 — this home could not check the connection now:
      its store did not answer, or the person's account could not be read
      fresh, or changed while a hello's device was admitted (reason
      `unavailable` for each: the work pauses, the pairing stands, the
      device says hello again), or a verification bound is spent (reason
      `rate_limited; retry_after_s=N`, the seconds until the bound opens
      again; the recorded sentence says whether it was the address's and
      the installation's or this device's own).
    * `closing`, 1001 (`closing`) — the opening of this CYFR that admitted
      the channel is ending: the channel's process registers under it
      (`CyfrWeb.LiveInstances`, kind `:device`) and ends on the message
      that ends every connection of it (`CyfrWeb.LiveSocket`).

  A renewal the gate refused was recorded by the gate; the close records
  nothing more.

  A refusal closes the channel for good. The transport sends the close
  frame but keeps delivering frames, pings and timers until the peer's
  close or its read timeout, so the refusal cancels every timer and marks
  the state closed, and from then on the channel records nothing and acts
  on nothing: one refused connection is one decision. Anything that
  arrives after the close stops the connection, so a peer that keeps
  sending cannot hold the process. A close the transport makes itself (a
  protocol error, bad UTF-8, a frame over the mount's cap, the idle
  timeout) records none, as a malformed HTTP request the server refuses
  records none.

  ## The context

  `connect/1` builds the unauthenticated context the channel holds, with
  `origin: :interactive` whatever the upgrade's query says: a decoded
  message cannot carry an origin, since `Prima.Device` refuses a field its
  type does not name, and the query is never read. The client's context
  carries the same origin.
  """

  @behaviour Phoenix.Socket.Transport

  alias Cyfr.Bus.{AthanorArchived, Session}
  alias Emissary.Web.StreamForwarder, as: Forwarder
  alias Prima.{Device, DeviceCert, StreamGrant}
  alias Prima.DeviceCert.{Challenge, Proof}
  alias Prima.Identity.Encoding
  alias Sanctum.Context

  # What the channel answers anything with once it closed: a stop the
  # transport ends the connection on, since the close frame is already
  # sent.
  @closed {:shutdown, :closed}

  # The largest frame read: twice the largest valid glass message, a
  # maximal intent of 65,840 bytes. The mount caps a single frame at the
  # same size, but the transport reassembles a fragmented message far past
  # it before this channel sees it.
  @max_frame_bytes 131_072

  # A verified glass is pinged this often, well inside the mount's
  # 90-second read timeout.
  @keepalive_ms 30_000

  # The intent that opens a declared stream, and the grants one connection
  # holds at most.
  @open_stream "streams.open"
  @max_grants 16

  # The mailbox depth past which the channel has fallen too far behind its
  # streams to deliver them faithfully.
  @max_backlog 1_000

  @typedoc """
  The channel's state:

    * `ctx` — the unauthenticated context `connect/1` built: this
      connection's request id and address, `origin: :interactive`.
    * `client` — the client's context once a proof verified, nil before.
    * `cert` — the certificate the verified client stands under, nil
      before.
    * `connect` — the body of the `connect` or `renew` the held challenge
      answers: `client_id` and the `certificate` that locates it.
    * `challenge` — the challenge held for this connection, nil when none
      is.
    * `hello` — a hello's exchange: nil before one, `{:asked, client_id,
      request}` while its request is out, `:admitted` once it was
      answered `admitted`.
    * `deadline` — the token and timer of the deadline the proof must
      arrive before, nil when none is held or the channel closed.
    * `expiry` — the token and timer of the bound certificate's expiry.
    * `keepalive` — the token and timer of the next ping.
    * `call_id` — the call id the channel assigned the message it decided
      last.
    * `received` — what a refusal of that message records of it: its
      type and field names, and an intent's argument names; empty for a
      frame that did not decode and for a timer.
    * `grants` — each stream open on this connection, by grant id: the
      grant, the stream's name, its forwarder and its deadline's timer.
    * `standing` — whether the channel hears the person's standing
      announcements.
    * `sessions` — the session ids this connection's unlocks reserved,
      which each standing report slides and its end retires.
    * `closed` — true once a refusal closed the channel: nothing after it
      is recorded or acted on.
  """
  @type state :: %{
          instance: Prima.Instance.t(),
          ctx: Context.t(),
          client: Context.t() | nil,
          cert: DeviceCert.t() | nil,
          connect: %{client_id: String.t(), certificate: DeviceCert.t()} | nil,
          challenge: Challenge.t() | nil,
          hello: {:asked, String.t(), Prima.SignIn.t()} | :admitted | nil,
          deadline: {reference(), reference()} | nil,
          expiry: {reference(), reference()} | nil,
          keepalive: {reference(), reference()} | nil,
          call_id: String.t() | nil,
          received: map(),
          grants: %{
            optional(String.t()) => %{
              grant: StreamGrant.t(),
              stream: String.t(),
              forwarder: pid(),
              timer: {reference(), reference()}
            }
          },
          standing: boolean(),
          sessions: [String.t()],
          closed: boolean()
        }

  @impl true
  def child_spec(_opts), do: :ignore

  # The connect is the channel's join, admitted as a request is
  # (`CyfrWeb.Ingress.admit_connect/1`): the channel's process holds a
  # ticket of its CYFR's gate for its life and keeps the instance it was
  # admitted for; a refusal is refused here, before any state is built.
  @impl true
  def connect(%{connect_info: connect_info}) do
    case CyfrWeb.Ingress.admit_connect(connect_info) do
      {:ok, instance} -> {:ok, joined(connect_info, instance)}
      {:error, _refusal} -> :error
    end
  end

  defp joined(connect_info, instance) do
    ctx =
      Context.build(
        instance: instance,
        request_id: Prima.UUID7.request_id(),
        client_ip: Sanctum.ClientIp.from_connect_info(connect_info),
        entry: Sanctum.ClientIp.ingress_from_connect_info(connect_info),
        peer: Sanctum.ClientIp.peer_from_connect_info(connect_info),
        origin: :interactive,
        via: :device
      )

    %{
      instance: instance,
      ctx: ctx,
      client: nil,
      cert: nil,
      connect: nil,
      challenge: nil,
      hello: nil,
      deadline: nil,
      expiry: nil,
      keepalive: nil,
      call_id: nil,
      received: %{},
      grants: %{},
      standing: false,
      sessions: [],
      closed: false
    }
  end

  # The connected process registers under the opening it was admitted
  # for, so that opening's close reaches it and no other's does.
  @impl true
  def init(state) do
    Prima.LoggerContext.set_request_id(state.ctx.request_id)
    :ok = CyfrWeb.LiveInstances.register(:device, state.instance)
    {:ok, arm(state, Challenge.lifetime_ms())}
  end

  @impl true
  def handle_in(_frame, %{closed: true} = state), do: {:stop, @closed, state}

  def handle_in({frame, opts}, state) do
    state = %{state | call_id: Prima.UUID7.generate_id("call"), received: %{}}

    with :ok <- bounded(frame),
         :text <- Keyword.get(opts, :opcode),
         {:ok, map} <- Prima.Json.decode(frame),
         {:ok, message} <- Device.decode(map, :glass) do
      receive_message(message, %{state | received: received(message)})
    else
      :oversize -> refuse(state, :oversize_frame)
      _malformed -> refuse(state, :malformed_frame)
    end
  end

  @impl true
  def handle_control(_frame, %{closed: true} = state), do: {:stop, @closed, state}
  def handle_control(_frame, state), do: {:ok, state}

  @impl true
  def handle_info(_message, %{closed: true} = state), do: {:stop, @closed, state}

  # The opening's close: the channel ends, its streams with it, and a
  # reconnect meets the gate. Nothing is refused, so nothing is recorded.
  def handle_info(:socket_drain, state),
    do: {:stop, :normal, {Device.close_code(:closing), "closing"}, state}

  def handle_info(
        {__MODULE__, :deadline, token},
        %{deadline: {token, _timer}, client: nil} = state
      ),
      do: refuse(assign_call(state), :proof_missing)

  # A verified connection's renewal challenge ran out unanswered: the
  # client keeps the certificate it stands under, and the challenge is
  # dropped.
  def handle_info({__MODULE__, :deadline, token}, %{deadline: {token, _timer}} = state),
    do: {:ok, %{state | challenge: nil, connect: nil, deadline: nil}}

  def handle_info({__MODULE__, :expiry, token}, %{expiry: {token, _timer}} = state) do
    if Sanctum.DeviceCerts.now() >= state.cert.expires_at,
      do: refuse(assign_call(state), :certificate_expired),
      else: {:ok, arm_expiry(state)}
  end

  def handle_info({__MODULE__, :keepalive, token}, %{keepalive: {token, _timer}} = state) do
    case Sanctum.DeviceCerts.verify_request(state.cert, state.client) do
      {:ok, client} ->
        {:push, {:ping, ""}, keepalive(%{state | client: carried(client, state)})}

      # A store that cannot answer now decides nothing: the next request
      # reads it again, and the ping keeps the glass.
      {:error, :unavailable} ->
        {:push, {:ping, ""}, keepalive(state)}

      {:error, reason} ->
        refuse(assign_call(state), reason, operation: "device.keepalive")
    end
  end

  # A grant's deadline: that stream ends; the channel stays.
  def handle_info({__MODULE__, {:grant, grant_id}, token}, state) do
    case Map.get(state.grants, grant_id) do
      %{timer: {^token, _timer}} ->
        {:push, revoke_frames(state, [grant_id]), drop_grants(state, [grant_id])}

      _stale ->
        {:ok, state}
    end
  end

  # A fact of a granted stream, delivered only to a client that keeps up
  # and still stands.
  def handle_info({__MODULE__, :fact, grant_id, message}, state) do
    case Map.get(state.grants, grant_id) do
      nil -> {:ok, state}
      granted -> deliver(granted, message, state)
    end
  end

  # A standing announcement about the person: the standing is read again
  # now, not at the next ping.
  def handle_info(message, %{client: %Context{} = client} = state)
      when is_struct(message, Session) or is_struct(message, AthanorArchived) do
    if about?(message, client), do: recheck(state), else: {:ok, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  # The channel's end, closed by either side or refused, ends the sessions
  # its unlocks reserved and their unspent tickets.
  @impl true
  def terminate(_reason, %{client: %Context{} = client, sessions: [_ | _] = sessions}) do
    Sanctum.DeviceUnlock.closed(client.instance, client.user_id, client.client_id, sessions)
  end

  def terminate(_reason, _state), do: :ok

  # ---------------------------------------------------------------------------
  # Before a proof verified: a hello's exchange on a connection that sent
  # nothing before it, `connect` or `renew`, then `proof`, and nothing
  # else.
  # ---------------------------------------------------------------------------

  defp receive_message({:hello, hello}, %{client: nil, connect: nil, hello: nil} = state),
    do: hello(hello, state)

  defp receive_message({:sign_in_answer, %{answer: answer}}, %{hello: {:asked, id, _}} = state),
    do: admit_device(id, answer, state)

  defp receive_message({:connect, body}, %{client: nil, connect: nil, hello: hello} = state)
       when hello in [nil, :admitted],
       do: listed(state, fn -> challenge(:connect, body, state) end)

  defp receive_message(
         {:renew, %{certificate: %DeviceCert{}} = body},
         %{client: nil, connect: nil, hello: hello} = state
       )
       when hello in [nil, :admitted],
       do: listed(state, fn -> challenge(:renew, body, state) end)

  # A renewal that names no certificate names no athanor or device key to
  # challenge.
  defp receive_message({:renew, _body}, %{client: nil, connect: nil, hello: hello} = state)
       when hello in [nil, :admitted],
       do: refuse(state, :unchallengeable)

  defp receive_message({:proof, %{proof: proof}}, %{client: nil} = state) do
    cond do
      is_nil(state.challenge) -> refuse(state, :proof_unchallenged)
      Sanctum.DeviceCerts.now() >= state.challenge.expires_at -> refuse(state, :proof_expired)
      true -> prove(proof, state)
    end
  end

  # An intent before a proof, a repeated confirmation among them, is
  # answered before the close, and its decision names the operation.
  defp receive_message({:intent, %{id: id, operation: operation}}, %{client: nil} = state) do
    refuse(state, :proof_missing,
      operation: operation,
      frames: [answer_refused(id, refusal(:proof_missing))]
    )
  end

  # While a hello's request is out, its answer is the one message taken.
  defp receive_message({_type, _body}, %{hello: {:asked, _id, _request}} = state),
    do: refuse(state, :proof_missing)

  defp receive_message({:connect, _body}, state), do: refuse(state, :second_connect)

  defp receive_message({_type, _body}, %{client: nil} = state),
    do: refuse(state, :proof_missing)

  # Once a proof verified: each discrete intent, checked and then through
  # the gate, the renewal exchange under the certificate the client
  # stands under, and a protected device's storage report.
  defp receive_message({:intent, intent}, state), do: admit(intent, state)

  # The device's standing report: what it says of its disks, and the one
  # thing that slides its sessions, once its standing is read again.
  defp receive_message({:capabilities, %{capabilities: names}}, state) do
    with :ok <- Sanctum.DeviceUnlock.report_storage(state.client, names),
         {:ok, client} <- Sanctum.DeviceCerts.verify_request(state.cert, state.client) do
      {:ok, slid(%{state | client: carried(client, state)})}
    else
      {:error, :contradictory} -> refuse(state, :malformed_frame)
      {:error, :unavailable} -> {:ok, state}
      {:error, reason} -> refuse(assign_call(state), reason, operation: "device.capabilities")
    end
  end

  defp receive_message({:renew, _body}, %{challenge: nil} = state),
    do: challenge(:renew, %{client_id: state.client.client_id, certificate: state.cert}, state)

  defp receive_message(
         {:proof, %{proof: proof}},
         %{challenge: %Challenge{purpose: :renew} = challenge} = state
       ) do
    if Sanctum.DeviceCerts.now() >= challenge.expires_at,
      do: refuse(state, :proof_expired),
      else: prove(proof, state)
  end

  defp receive_message({_type, _body}, state), do: refuse(state, :not_accepted)

  # Through the tunnel a connect or a renewal needs its peer on the device
  # list: a joining peer, one on no install row, is served a hello and its
  # answer alone, and its admission lists it, so the connect that follows
  # an admission on the same connection stands (`CyfrWeb.Ingress`). A
  # listed installation of a person the door no longer admits reads the
  # door's own answer (`Sanctum.Link.refusal/2`), and one the store does
  # not speak for is told to try again, never that it is not listed.
  defp listed(%{ctx: %{entry: :tunnel, peer: peer}} = state, next) do
    case Sanctum.Link.reach(state.instance, peer) do
      {:standing, _install} -> next.()
      _unlisted -> refused(state, Sanctum.Link.refusal(state.instance, peer))
    end
  end

  defp listed(_state, next), do: next.()

  # A socket of a tunnel peer whose device was admitted gives back its
  # seat and its key's place among the joining (`Sanctum.Link.admitted/2`).
  # A socket of any other entry holds neither.
  defp admitted(%{ctx: %{entry: :tunnel, peer: peer}} = state) when is_binary(peer),
    do: Sanctum.Link.admitted(state.instance, peer)

  defp admitted(_state), do: :ok

  # A hello: a paired-client id reserved for the device, made as every
  # client id is, and the request `Sanctum.DeviceUnlock.hello/6` holds for
  # it, which the channel waits on until it expires.
  defp hello(hello, state) do
    client_id = Prima.UUID7.generate_id("pcl")

    case Sanctum.DeviceUnlock.hello(
           state.instance,
           client_id,
           hello,
           state.ctx.entry,
           state.ctx.peer,
           state.ctx.client_ip
         ) do
      {:ok, request} ->
        state = arm(%{state | hello: {:asked, client_id, request}}, Prima.SignIn.lifetime_ms())
        {:reply, :ok, {:text, wire({:sign_in_request, %{request: request}})}, state}

      {:error, reason} ->
        refused(state, reason)
    end
  end

  # The device's answer to its hello's request: the person admitted and
  # the device paired, and the connection fresh again, bounded by the
  # challenge's lifetime, for the `connect` under its new certificate.
  defp admit_device(client_id, answer, state) do
    case Sanctum.DeviceUnlock.admit(
           state.instance,
           client_id,
           answer,
           state.ctx.entry,
           state.ctx.peer
         ) do
      {:ok, admitted} ->
        admitted(state)
        state = arm(%{state | hello: :admitted}, Challenge.lifetime_ms())
        {:reply, :ok, {:text, wire({:admitted, admitted})}, state}

      {:error, reason} ->
        refused(state, reason)
    end
  end

  # The challenge for this connection's `connect` or `renew`: the home the
  # certificate names, which the verifier holds to this one, its athanor,
  # the device key the client the glass named stores for the kid the
  # certificate names (`Sanctum.DeviceCerts.challenge_key/3`), that client
  # id, and a nonce drawn here. A renewal's certificate only locates the
  # client: the verifier holds the proof to the device key the client's
  # row stores.
  defp challenge(purpose, %{client_id: client_id, certificate: certificate} = body, state) do
    connection = Map.merge(body, %{source: state.ctx.client_ip, entry: state.ctx.entry})

    with {:ok, device_key} <-
           Sanctum.DeviceCerts.challenge_key(state.instance, purpose, connection),
         {:ok, challenge} <-
           Challenge.new(
             purpose: purpose,
             home: certificate.audience,
             athanor: certificate.athanor,
             client_id: client_id,
             device_key: device_key,
             nonce: :crypto.strong_rand_bytes(Challenge.nonce_bytes()),
             now: Sanctum.DeviceCerts.now()
           ) do
      state = arm(%{state | connect: body, challenge: challenge}, Challenge.lifetime_ms())
      {:reply, :ok, {:text, wire({:challenge, %{challenge: challenge}})}, state}
    else
      {:error, reason} when reason == :unavailable or is_tuple(reason) -> refuse(state, reason)
      {:error, _unchallengeable} -> refuse(state, :unchallengeable)
    end
  end

  # A proof goes to the verifier with the message and the challenge held
  # for it; the challenge is answered once, whatever the verdict.
  defp prove(proof, %{challenge: %Challenge{purpose: purpose} = challenge} = state) do
    connection = Map.merge(state.connect, %{source: state.ctx.client_ip, entry: state.ctx.entry})

    case Sanctum.DeviceCerts.verify_connect(state.instance, connection, proof, challenge) do
      {:ok, client} when purpose == :connect ->
        verified(state, client, state.connect.certificate, [])

      {:ok, client} ->
        renew(proof, client, %{state | challenge: nil})

      {:error, reason} ->
        refuse(state, reason)
    end
  end

  # The one operation a renewal's context is used for: `pairing.renew`,
  # through the gate, with the device key the proof was made by. The
  # replacement is checked as every request's certificate is before the
  # client stands under it.
  defp renew(proof, client, state) do
    ctx = %{
      carried(client, state)
      | call_id: state.call_id,
        confirmation_id: nil,
        origin: :interactive
    }

    args = %{
      "action" => "renew",
      "client_id" => ctx.client_id,
      "device_key" => Encoding.b64(proof.challenge.device_key),
      "proof" => Proof.encode(proof)
    }

    case Sanctum.Gate.call_external("pairing", ctx, args, call_id: state.call_id) do
      {:ok, %{certificate: issued}} ->
        with {:ok, certificate} <- DeviceCert.decode(issued),
             {:ok, client} <- Sanctum.DeviceCerts.verify_request(certificate, ctx) do
          verified(state, client, certificate, [{:certificate, %{certificate: certificate}}])
        else
          # The gate decided the renewal under its call id; the refusal of
          # its replacement is a decision of its own.
          {:error, reason} -> refuse(assign_call(state), reason, operation: "device.renew")
        end

      {:error, reason} ->
        refuse(state, :renewal_refused, refusal: renewal_refusal(reason), record: false)
    end
  end

  # A client that proved its key: its context, the certificate it stands
  # under, no challenge or proof deadline, its expiry and its keepalive
  # armed, and `standing` answered after anything the caller sends first.
  defp verified(state, client, certificate, frames) do
    cancel(state.deadline)

    state =
      %{
        state
        | client: carried(client, state),
          cert: certificate,
          connect: nil,
          challenge: nil,
          deadline: nil
      }
      |> arm_expiry()
      |> keepalive()

    standing =
      {:standing,
       %{
         client_id: state.client.client_id,
         athanor: state.client.athanor_id,
         expires_at: certificate.expires_at
       }}

    {:push, Enum.map(frames ++ [standing], &{:text, wire(&1)}), state}
  end

  # What this connection brings to the client's context: its request
  # correlation and its address.
  # The channel's peer goes with the client, so what it is issued or
  # unlocks through the tunnel records that installation
  # (`Sanctum.Link.via/2`).
  defp carried(%Context{} = client, state),
    do: %{
      client
      | request_id: state.ctx.request_id,
        client_ip: state.ctx.client_ip,
        peer: state.ctx.peer
    }

  # An intent is dispatched only under a certificate and a standing read
  # now: knowing who is calling comes first, and a client whose
  # certificate or standing no longer holds is answered, then closed,
  # whatever its intent holds. A stream's open hears the person's standing
  # announcements before that read: one that lands after the read, while
  # the name is taken apart, the gate admits the stream or before its
  # grant is delivered, waits in the mailbox and closes the channel once
  # the answer is out, rather than passing unheard until the next ping.
  #
  # Then the intent's arguments name no action: its operation does
  # (`Prima.OperationName.call/2`), refused as a refusal before the gate:
  # recorded, answered, the channel kept.
  defp admit(%{id: id, operation: operation} = intent, state) do
    state = if operation == @open_stream, do: hear_standing(state), else: state

    case Sanctum.DeviceCerts.verify_request(state.cert, state.client) do
      {:ok, client} ->
        converted(intent, %{state | client: carried(client, state)})

      {:error, reason} ->
        refusal = refusal(reason)

        refuse(state, reason,
          refusal: refusal,
          operation: operation,
          frames: [answer_refused(id, refusal)]
        )
    end
  end

  defp converted(%{id: id, operation: operation, args: args} = intent, state) do
    case Prima.OperationName.call(operation, args) do
      {:ok, {tool, args}} ->
        dispatch(%{intent | args: args}, tool, state)

      {:error, reason} ->
        refusal = %{Sanctum.Refusals.classify(reason) | stage: :admission}
        {tool, action} = names(operation)
        record(state, refusal, tool, action)
        {:reply, :ok, answer_refused(id, refusal), state}
    end
  end

  # `streams.open` takes its arguments as the frame sent them, the action
  # the conversion added taken away again.
  defp dispatch(%{operation: @open_stream, args: args} = intent, _tool, state),
    do: open_stream(%{intent | args: Map.delete(args, "action")}, state)

  defp dispatch(intent, tool, state), do: act(intent, tool, state)

  defp act(%{id: id, operation: operation, args: args} = intent, tool, state) do
    ctx = %{
      state.client
      | request_id: state.ctx.request_id,
        call_id: state.call_id,
        confirmation_id: Map.get(intent, :confirmation_id),
        origin: :interactive
    }

    {answer, state} =
      case Sanctum.Gate.call_external(tool, ctx, args, call_id: state.call_id) do
        {:ok, result} -> {%{id: id, result: result}, unlocked(operation, result, state)}
        {:error, reason} -> {%{id: id, error: error(reason)}, state}
      end

    {:reply, :ok, {:text, wire({:answer, answer})}, state}
  end

  # ---------------------------------------------------------------------------
  # Streams
  # ---------------------------------------------------------------------------

  # `streams.open`: the stream and subject read as a frame's open reads
  # them, the connection's bound, then the gate's stream admission. A
  # refusal here, before the gate, is recorded as one; the gate records
  # its own.
  defp open_stream(%{id: id, args: args}, state) do
    ctx = %{
      state.client
      | request_id: state.ctx.request_id,
        call_id: state.call_id,
        confirmation_id: nil,
        origin: :interactive
    }

    with {:ok, name, subject} <- stream_args(args),
         :ok <- grant_room(state) do
      case Sanctum.Gate.open_stream(ctx, name, subject) do
        {:ok, grant} ->
          granted(id, name, grant, ctx, state)

        {:error, refusal} ->
          {:reply, :ok, {:text, wire({:answer, %{id: id, error: error(refusal)}})}, state}
      end
    else
      {:error, reason} ->
        refusal = %{Sanctum.Refusals.classify(reason) | stage: :admission}
        record(state, refusal, "streams", "open")
        {:reply, :ok, answer_refused(id, refusal), state}
    end
  end

  defp stream_args(args) do
    stream = Map.get(args, "stream")
    subject = Map.get(args, "subject")

    cond do
      Map.keys(args) -- ["stream", "subject"] != [] ->
        {:error, {:invalid_argument, "streams.open takes a stream and, for some, a subject"}}

      not Prima.Manifest.Tincture.stream_name?(stream) ->
        {:error, {:invalid_argument, "streams.open needs the name of a declared stream"}}

      not (is_nil(subject) or Prima.Manifest.Tincture.literal_subject?(subject)) ->
        {:error, {:invalid_argument, "The subject must be a literal subject or absent"}}

      true ->
        {:ok, stream, subject}
    end
  end

  defp grant_room(%{grants: grants}) when map_size(grants) < @max_grants, do: :ok
  defp grant_room(_state), do: {:error, :stream_limit}

  # An admitted open: its forwarder subscribed to the one topic the grant
  # admits before the grant is answered, its declared refresh read after
  # that, and its deadline armed; the person's standing announcements are
  # heard from before the open's standing read (`admit/2`).
  defp granted(id, name, grant, ctx, state) do
    actor = Context.actor(state.client)
    topic = Cyfr.Bus.granted_topic(actor, grant)

    with {:ok, forwarder} <-
           Forwarder.start(
             self(),
             __MODULE__,
             grant.grant_id,
             actor,
             topic,
             payload_struct(grant)
           ) do
      case refreshed(name, ctx, grant) do
        {:ok, items} ->
          deliver_grant(id, name, grant, forwarder, items, state)

        :unread ->
          Forwarder.stop(forwarder)
          undeliverable(id, grant, state)
      end
    else
      {:error, _unstarted} -> undeliverable(id, grant, state)
    end
  end

  # The stream's current state, as its declaration reads it, each item
  # projected to the grant's fields and marked `refresh`. A stream that
  # declares none has none to give.
  defp refreshed(name, ctx, grant) do
    with {:ok, {_provider, %Prima.Provider.Stream{refresh: {module, function}}}} <-
           Sanctum.Catalog.lookup_stream(name) do
      case apply(module, function, [ctx, grant.subject]) do
        {:ok, items} when is_list(items) ->
          {:ok, Enum.map(items, &Map.put(StreamGrant.project(grant, &1), "refresh", true))}

        _unread ->
          :unread
      end
    else
      _no_refresh -> {:ok, []}
    end
  end

  # An admitted open no forwarder could hear: the client is told, and the
  # grant it was admitted for is revoked at once, so nothing waits on it.
  defp undeliverable(id, grant, state) do
    error = %{
      "class" => "unavailable",
      "message" => "This CYFR could not deliver the stream now; open it again shortly"
    }

    frames = [
      {:answer, %{id: id, error: error}},
      {:revoke, %{client_id: state.client.client_id, grant_id: grant.grant_id}}
    ]

    {:push, Enum.map(frames, &{:text, wire(&1)}), state}
  end

  defp deliver_grant(id, name, grant, forwarder, refresh, state) do
    timer =
      timer(
        nil,
        {:grant, grant.grant_id},
        DateTime.diff(grant.deadline, DateTime.utc_now(), :millisecond)
      )

    state =
      state
      |> put_in([:grants, grant.grant_id], %{
        grant: grant,
        stream: name,
        forwarder: forwarder,
        timer: timer
      })

    body =
      %{
        grant_id: grant.grant_id,
        stream: name,
        projection: grant.projection,
        expires_at: DateTime.to_unix(grant.deadline, :millisecond)
      }
      |> then(fn body ->
        if grant.subject, do: Map.put(body, :subject, grant.subject), else: body
      end)

    frames =
      [
        {:answer, %{id: id, result: %{"grant_id" => grant.grant_id}}},
        {:grant, body}
      ] ++ Enum.map(refresh, &{:event, %{grant_id: grant.grant_id, payload: &1}})

    {:push, Enum.map(frames, &{:text, wire(&1)}), state}
  end

  # The one struct the grant's topic carries (the bus roster's).
  defp payload_struct(%StreamGrant{topic: key}),
    do: Enum.find_value(Cyfr.Bus.topics(), fn row -> row.key == key && row.struct end)

  defp hear_standing(%{standing: true} = state), do: state

  defp hear_standing(state) do
    :ok = Cyfr.Bus.subscribe_standing(state.instance)
    %{state | standing: true}
  end

  defp deliver(%{grant: grant}, message, state) do
    cond do
      overflowing?() ->
        grant_ids = Map.keys(state.grants)
        {:push, revoke_frames(state, grant_ids), drop_grants(state, grant_ids)}

      Sanctum.Caller.fresh?(state.client) ->
        {:push, event(grant, message), state}

      true ->
        case Sanctum.DeviceCerts.verify_request(state.cert, state.client) do
          {:ok, client} ->
            {:push, event(grant, message), %{state | client: carried(client, state)}}

          # A store that cannot answer now cannot vouch for the client: the
          # fact is not delivered, and its stream ends, as on overflow, so
          # the client opens it again rather than miss a fact unawares.
          {:error, :unavailable} ->
            {:push, revoke_frames(state, [grant.grant_id]), drop_grants(state, [grant.grant_id])}

          {:error, reason} ->
            refuse(assign_call(state), reason, operation: "device.event")
        end
    end
  end

  defp event(grant, %{} = message) do
    payload = StreamGrant.project(grant, Map.from_struct(message))
    {:text, wire({:event, %{grant_id: grant.grant_id, payload: payload}})}
  end

  defp overflowing? do
    {:message_queue_len, depth} = Process.info(self(), :message_queue_len)
    depth > @max_backlog
  end

  # The session an answered unlock reserved, kept for the standing reports
  # and the channel's end.
  defp unlocked("session.unlock", %{session_id: session_id}, state) when is_binary(session_id),
    do: %{state | sessions: Enum.uniq([session_id | state.sessions])}

  defp unlocked(_operation, _result, state), do: state

  # A standing report slides the sessions this connection's unlocks
  # reserved and forgets the ones that ended; a store that cannot answer
  # moves none, and they end at their expiry.
  defp slid(%{sessions: []} = state), do: state

  defp slid(state) do
    case Sanctum.DeviceUnlock.slide(state.client, state.sessions) do
      {:ok, live} -> %{state | sessions: live}
      {:error, :unavailable} -> state
    end
  end

  defp recheck(state) do
    case Sanctum.DeviceCerts.verify_request(state.cert, state.client) do
      {:ok, client} -> {:ok, %{state | client: carried(client, state)}}
      {:error, :unavailable} -> {:ok, state}
      {:error, reason} -> refuse(assign_call(state), reason, operation: "device.standing")
    end
  end

  # Which standing announcements are about this client's person.
  defp about?(%Session{kind: kind, user_id: user_id}, ctx),
    do: kind != :created and user_id == ctx.user_id

  defp about?(%AthanorArchived{athanor_id: athanor_id}, ctx), do: athanor_id == ctx.athanor_id

  # `revoke` for each of `grant_ids`, naming the client.
  defp revoke_frames(state, grant_ids) do
    for grant_id <- grant_ids,
        do: {:text, wire({:revoke, %{client_id: state.client.client_id, grant_id: grant_id}})}
  end

  defp drop_grants(state, grant_ids) do
    for grant_id <- grant_ids,
        %{forwarder: forwarder, timer: timer} <- [state.grants[grant_id]] do
      cancel(timer)
      Forwarder.stop(forwarder)
    end

    %{state | grants: Map.drop(state.grants, grant_ids)}
  end

  # A change that waits for its fresh confirmation is answered in its
  # signal's `{tag, payload}` shape (`Prima.ConsentSignal`); every other
  # refusal by its class and sentence.
  defp error(reason) do
    refusal = Sanctum.Refusals.classify(reason)

    if Prima.ConsentSignal.signal?(refusal.reason),
      do: Prima.ConsentSignal.data(refusal.reason),
      else: %{"class" => Atom.to_string(refusal.class), "message" => refusal.message}
  end

  # ---------------------------------------------------------------------------
  # Refusals: one decision each, then the close.
  # ---------------------------------------------------------------------------

  # One decision under the call id assigned the refused message, under
  # the client's identity once one is established and none before, naming
  # the operation an intent gave, or `device.<what>` for a check of the
  # client's standing made on a frame or a timer of the channel's own
  # (its capabilities report, keepalive, renewal, an event's delivery, a
  # standing announcement); then the close, after `:frames`. The
  # state is closed for good first, every timer cancelled, so a frame or
  # a timer the transport still delivers before the peer's close records
  # nothing. `record: false` closes a refusal the gate already recorded.
  defp refuse(state, reason, opts \\ []) do
    for timer <- [state.deadline, state.expiry, state.keepalive], do: cancel(timer)
    refusal = Keyword.get_lazy(opts, :refusal, fn -> refusal(reason) end)
    code = close_code(refusal)
    # Each stream ends with the connection, and a client whose standing
    # ended is told its pairing ended too.
    revokes = revoke_frames_on_close(state, code)
    state = drop_grants(state, Map.keys(state.grants))
    state = %{state | deadline: nil, expiry: nil, keepalive: nil, closed: true}

    if Keyword.get(opts, :record, true) do
      {tool, action} = names(Keyword.get(opts, :operation))
      record(state, refusal, tool, action)
    end

    close(state, code, close_reason(refusal), Keyword.get(opts, :frames, []) ++ revokes)
  end

  defp revoke_frames_on_close(%{client: %Context{client_id: client_id}} = state, code) do
    pairing =
      if code == Device.close_code(:standing_ended),
        do: [{:text, wire({:revoke, %{client_id: client_id}})}],
        else: []

    revoke_frames(state, Map.keys(state.grants)) ++ pairing
  end

  defp revoke_frames_on_close(_state, _code), do: []

  # One refused decision under the call id assigned the refused message,
  # in the channel's CYFR: under the established client, or under no
  # person before one is.
  defp record(state, refusal, tool, action) do
    subject = state.client || state.instance

    decision =
      Sanctum.Decisions.refused(subject, refusal,
        call_id: state.call_id,
        request_id: state.ctx.request_id,
        plane: :external,
        tool: tool,
        action: action
      )

    Sanctum.Decisions.open(subject, decision, %{input: state.received})
  end

  defp close(state, code, reason, []), do: {:stop, :normal, {code, reason}, state}
  defp close(state, code, reason, frames), do: {:stop, :normal, {code, reason}, frames, state}

  # The close reason is the refusal's class; a spent bound adds when to
  # try again, in whole seconds.
  defp close_reason(%Prima.Refusal{reason: {spent, retry_after_ms}} = refusal)
       when spent in [:rate_limited, :device_rate_limited],
       do: "#{refusal.class}; retry_after_s=#{retry_after_s(retry_after_ms)}"

  defp close_reason(%Prima.Refusal{class: class}), do: Atom.to_string(class)

  defp retry_after_s(ms), do: max(div(ms + 999, 1_000), 1)

  defp close_code(%Prima.Refusal{reason: reason})
       when reason in [:oversize_frame, :malformed_frame],
       do: Device.close_code(:malformed)

  defp close_code(%Prima.Refusal{reason: reason, class: :unauthenticated})
       when reason in [:expired, :certificate_expired, :bad_signature, :stale_head],
       do: Device.close_code(:renew)

  defp close_code(%Prima.Refusal{class: :forbidden}), do: Device.close_code(:standing_ended)

  defp close_code(%Prima.Refusal{class: class})
       when class in [:unavailable, :rate_limited, :not_owner],
       do: Device.close_code(:try_again)

  defp close_code(%Prima.Refusal{}), do: Device.close_code(:unproven)

  # A hello's or its answer's refusal: told first, as `refused` with the
  # refusal's class and its sentence, then closed by the channel's table
  # and recorded as every refusal is.
  defp refused(state, reason) do
    refusal = admission_refusal(reason)
    error = %{"class" => Atom.to_string(refusal.class), "message" => refusal.message}
    refuse(state, reason, refusal: refusal, frames: [{:text, wire({:refused, %{error: error}})}])
  end

  # A hello's or its answer's refusal, in the channel's table, with the
  # refusal table's sentence for it (`Prima.Refusal`), the one a person
  # reads. A head that moved while the device was admitted is a refresh
  # that raced the hello, never a certificate to renew: a pause, after
  # which the device says hello again.
  defp admission_refusal(:stale_head),
    do: %{refusal(:stale_head) | class: :unavailable, message: sentence_of(:stale_head)}

  defp admission_refusal(reason), do: %{refusal(reason) | message: sentence_of(reason)}

  defp sentence_of(reason), do: Sanctum.Refusals.classify(reason).message

  defp answer_refused(id, %Prima.Refusal{} = refusal) do
    error = %{"class" => Atom.to_string(refusal.class), "message" => refusal.message}
    {:text, wire({:answer, %{id: id, error: error}})}
  end

  # A renewal the gate refused, in the class and sentence the gate gave
  # it, so its close says what ended it.
  defp renewal_refusal(reason) do
    refusal = Sanctum.Refusals.classify(reason)
    %{refusal | reason: :renewal_refused, stage: :admission}
  end

  defp refusal(reason) do
    %Prima.Refusal{
      class: class(reason),
      reason: reason,
      message: sentence(reason),
      stage: :admission
    }
  end

  defp class(reason)
       when reason in [:revoked, :not_standing, :identity_gone, :removed_here, :link_refused],
       do: :forbidden

  defp class({:door, :unavailable}), do: :unavailable
  defp class({:door, _reason}), do: :forbidden
  # The invitation's, the door's and the bound on sign-in starts' refusals
  # are the refusal table's, one class for one refusal (`Prima.Refusal`).
  defp class(reason)
       when reason in [:chat_full, :sign_ins_from_here] or
              (is_tuple(reason) and
                 elem(reason, 0) in [:not_invited, :invitation_for, :limit_reached]),
       do: Sanctum.Refusals.classify(reason).class

  # An account that could not be read fresh is a pause, as a store that
  # could not answer is: never a sign-out.
  defp class(reason) when reason in [:unavailable, :identity_stale], do: :unavailable

  defp class({spent, _retry_after_ms}) when spent in [:rate_limited, :device_rate_limited],
    do: :rate_limited

  defp class(_reason), do: :unauthenticated

  defp sentence(:oversize_frame), do: "The frame is larger than any device protocol message"
  defp sentence(:malformed_frame), do: "The frame is not a device protocol message a device sends"
  defp sentence(:proof_missing), do: "The device has not proven its key on this connection"
  defp sentence(:proof_unchallenged), do: "The proof answers no challenge this connection holds"
  defp sentence(:proof_expired), do: "The proof arrived after its challenge expired"
  defp sentence(:proof_refused), do: "The device's proof of its key was refused"
  defp sentence(:second_connect), do: "This connection has already presented its certificate"
  defp sentence(:unchallengeable), do: "This CYFR cannot challenge the device's certificate"
  defp sentence(:not_accepted), do: "This connection does not take that message"

  defp sentence(reason) when reason in [:expired, :certificate_expired],
    do: "The device's certificate has expired; renew it"

  defp sentence(:bad_signature),
    do: "The device's certificate is not one this CYFR holds; renew it"

  defp sentence(:stale_head),
    do: "The device's certificate names another account head than its record; renew it"

  defp sentence(:not_yet_valid), do: "The device's certificate is not valid yet"
  defp sentence(:wrong_audience), do: "The device's certificate is for another CYFR"

  defp sentence(:client_mismatch),
    do: "The device's certificate names another client than this connection's"

  defp sentence(:identity_stale), do: Prima.Refusal.message(:identity_stale)

  defp sentence(:revoked), do: "This device's pairing was revoked"

  defp sentence(:not_standing),
    do: "The person behind this device no longer stands in this athanor"

  defp sentence(:unavailable), do: "This CYFR could not check the device now; retry shortly"

  defp sentence({:rate_limited, retry_after_ms}),
    do:
      "Too many device verifications from this address or across this CYFR; " <>
        "retry in #{retry_after_s(retry_after_ms)} s"

  defp sentence({:device_rate_limited, retry_after_ms}),
    do: "This device has made too many verifications; retry in #{retry_after_s(retry_after_ms)} s"

  defp sentence(_reason), do: "The device's certificate could not be renewed"

  # ---------------------------------------------------------------------------
  # Plumbing
  # ---------------------------------------------------------------------------

  # A frame is read only within the bound; anything but bytes is no frame
  # this channel reads.
  defp bounded(frame) when is_binary(frame) and byte_size(frame) > @max_frame_bytes,
    do: :oversize

  defp bounded(frame) when is_binary(frame), do: :ok
  defp bounded(_frame), do: :malformed

  # `tool.action`, as the decision and the gate name it.
  defp names(operation) do
    case Prima.OperationName.parse(operation) do
      {:ok, names} -> names
      :error -> {nil, nil}
    end
  end

  # A timer message decided on its own, not on a frame: its own call id,
  # and nothing received.
  defp assign_call(state),
    do: %{state | call_id: Prima.UUID7.generate_id("call"), received: %{}}

  # What a refusal of `message` records of it: its type and the names of
  # its fields, and an intent's argument names. Never a value: a hello
  # carries the setup token, an answer its
  # signature, a connect its certificate.
  defp received({type, body}) do
    received = %{"type" => Atom.to_string(type), "field_names" => field_names(body)}

    case body do
      %{args: args} when type == :intent -> Map.put(received, "arg_names", field_names(args))
      _other -> received
    end
  end

  defp field_names(map), do: map |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()

  # The proof must arrive within `ms`: a timer whose token the state
  # holds, replacing the one before, so a stale timer decides nothing. It
  # counts time passed, not a clock's reading, so no clock set back keeps a
  # challenge or a hello's request open longer.
  defp arm(state, ms), do: %{state | deadline: timer(state.deadline, :deadline, ms)}

  # The bound certificate's expiry, on this home's clock.
  defp arm_expiry(state),
    do: %{
      state
      | expiry: timer(state.expiry, :expiry, state.cert.expires_at - Sanctum.DeviceCerts.now())
    }

  defp keepalive(state),
    do: %{state | keepalive: timer(state.keepalive, :keepalive, @keepalive_ms)}

  defp timer(previous, kind, ms) do
    cancel(previous)
    token = make_ref()
    {token, Process.send_after(self(), {__MODULE__, kind, token}, max(ms, 0))}
  end

  defp cancel({_token, timer}), do: Process.cancel_timer(timer)
  defp cancel(nil), do: false

  defp wire(message), do: message |> Device.encode() |> Jason.encode!()
end
