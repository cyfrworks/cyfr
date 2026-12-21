# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.Web.DeviceChannelTest do
  @moduledoc """
  The device channel.

  The upgrade admits nothing and holds an unauthenticated context whose
  origin is `interactive` whatever the query says. A device new here opens
  with `hello`, is answered a `sign_in_request`, answers it, and is
  answered `admitted` with its client and certificate, then connects on
  the same connection as any client does. `connect` is answered
  with a `connect` challenge bound to this home, the certificate and the
  client, and a proof goes to `Sanctum.DeviceCerts.verify_connect/3`: a
  verified one sets the client's context (`:device`, its client id),
  clears the challenge and its deadline and answers `standing`; each
  intent after it is checked against the certificate and the client's
  standing, read anew, then dispatched through the gate under that
  context. A glass renews through the fixed renewal exchange, under the
  key its paired-client row stores, and the replacement is checked before
  anything else is admitted. After a proof the channel pings every 30
  seconds, reads the standing again at each ping, and closes when its
  certificate expires unrenewed.

  A client's intent `streams.open` is admitted by the gate's stream entry
  and answered with its grant; each fact of the granted topic is an
  `event`, and a stream ends with `revoke` naming its grant at its
  deadline, on overflow, and when the client's standing ends, which also
  revokes the client's pairing and closes the channel `4403`; a
  certificate that expires ends its streams and closes `4408`. A glass
  that slept past its certificate renews before any intent is admitted.

  A refused connection is one decision, counted by the connection's
  request id, under the call id the channel assigned the refused message,
  with its refusal class, no call row of the transport's, and the
  socket closes `4400` for a frame the protocol refuses by its shape or
  size, `4401` for a connection that has not proven its key, `4403` for a
  client whose standing ended and `4408` for a certificate to renew, the
  class as the close reason. The refusal closes the channel for good:
  anything the transport delivers after it records nothing and stops the
  connection. A failed connect proof counts against the connect bound,
  which renewals are not held to.

  Every paired device here is paired as a hello pairs one
  (`Sanctum.Test.Devices.paired!/1`), and the hello's own exchange runs on
  the channel against a scripted directory. No WebSocket client is in the dependencies, so the
  transport callbacks are driven directly, as the transport drives them
  (`connect/1`, `init/1`, `handle_in/2`, `handle_info/2`,
  `handle_control/2`), and timers the channel arms arrive in the test
  process that drove it. The endpoint's mount is read through
  `CyfrWeb.Endpoint.__sockets__/0`, the upgrade is driven through the
  endpoint on the test adapter, and one case speaks the WebSocket protocol
  over a socket to a real listener, to show a refused connection's process
  ends.
  """

  # The rate limiter's table and the settings' cache are the node's.
  use CyfrWeb.ConnCase, async: false

  # A WebSocket client over a raw TCP socket. The device mount checks the
  # origin, so each case opens it with no headers of its own: no `Origin`.
  import Cyfr.Test.FrameSocket, only: [ws_open: 3, ws_send: 2, ws_recv: 1, ws_recv: 2]
  import Ecto.Query, only: [from: 2]

  import ExUnit.CaptureLog, only: [with_log: 2]

  alias Emissary.Web.DeviceChannel
  alias Prima.{Device, DeviceCert}
  alias Prima.DeviceCert.{Challenge, Proof}
  alias Sanctum.Context
  alias Sanctum.Test.DirectoryServer

  @vectors Path.expand("../../../../../tests/fixtures/device.json", __DIR__)
  @external_resource @vectors

  # The setup token of the cases about an account at a scripted directory
  # (`@describetag :account`): an installation not yet set up admits its
  # first person under it.
  @token String.duplicate("7a", 32)

  setup context do
    # A connect is admitted first (`CyfrWeb.Ingress.admit_connect/1`), on
    # every route, for the suite's CYFR, whose rows the channel reads.
    CyfrWeb.ServedInstance.serve(
      acquire: fn _route, _served -> {:ok, Cyfr.Test.Instances.a()} end
    )

    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    if context[:account], do: :ok, else: {:ok, glass: glass()}
  end

  # ==========================================================================
  # The mount and the upgrade
  # ==========================================================================

  describe "the mount" do
    test "the endpoint mounts the channel at /device, a WebSocket carrying the address and no session" do
      assert [{"/device", DeviceChannel, opts}] =
               Enum.filter(CyfrWeb.Endpoint.__sockets__(), &match?({"/device", _, _}, &1))

      assert opts[:websocket][:connect_info] == [:peer_data, :x_headers, :uri]
      assert opts[:longpoll] == false
    end

    test "the mount caps a frame, and its idle timeout sits above the proof deadline and the ping" do
      {"/device", DeviceChannel, opts} =
        Enum.find(CyfrWeb.Endpoint.__sockets__(), &match?({"/device", _, _}, &1))

      assert opts[:websocket][:max_frame_size] == 131_072
      assert opts[:websocket][:timeout] == 90_000
      assert opts[:websocket][:timeout] > Challenge.lifetime_ms()
      assert opts[:websocket][:timeout] > 30_000
    end

    test "the upgrade admits nothing and holds an interactive context, whatever the query says",
         %{conn: conn} do
      # The upgrade's own check reads a `host` header, which the test
      # adapter carries only as the conn's field.
      conn =
        %{conn | req_headers: [{"host", conn.host} | conn.req_headers]}
        |> put_req_header("connection", "upgrade")
        |> put_req_header("upgrade", "websocket")
        |> put_req_header("sec-websocket-key", Base.encode64(:crypto.strong_rand_bytes(16)))
        |> put_req_header("sec-websocket-version", "13")
        |> put_req_header("cookie", "_cyfr_key=not-a-session")
        |> Phoenix.ConnTest.dispatch(
          CyfrWeb.Endpoint,
          :get,
          "/device/websocket?origin=programmatic&client_id=pcl_query"
        )

      assert conn.state == :upgraded
      {_adapter, %{ref: ref}} = conn.adapter
      assert_received {^ref, :upgrade, {:websocket, {DeviceChannel, state, _opts}}}

      assert state.ctx.origin == :interactive
      assert state.ctx.authenticated == false
      assert is_nil(state.ctx.user_id) and is_nil(state.ctx.athanor_id)
      assert is_nil(state.ctx.client_id) and is_nil(state.ctx.session_token_hash)
      assert "req_" <> _ = state.ctx.request_id
      assert is_nil(state.client) and is_nil(state.connect) and is_nil(state.challenge)
    end
  end

  # ==========================================================================
  # The context
  # ==========================================================================

  describe "the context" do
    test "connect/1 holds an unauthenticated interactive context and reads no origin from the query" do
      {:ok, state} = DeviceChannel.connect(transport_info(%{"origin" => "programmatic"}))
      {:ok, state} = DeviceChannel.init(state)

      assert %Sanctum.Context{origin: :interactive, authenticated: false, plane: :external} =
               state.ctx

      assert state.ctx.client_ip == "127.0.0.1"
    end

    test "the context stays interactive through connect", %{glass: glass} do
      {:ok, state} = DeviceChannel.connect(transport_info(%{"origin" => "webhook"}))
      {:ok, state} = DeviceChannel.init(state)

      assert {:reply, :ok, {:text, _challenge}, state} =
               send_frame(state, connect_message(glass))

      assert state.ctx.origin == :interactive
    end

    test "a message carrying an origin is refused by its shape", %{glass: glass} do
      state = channel()
      message = Map.put(connect_message(glass), "origin", "programmatic")
      assert_refused(send_frame(state, message), 4400)
    end
  end

  # ==========================================================================
  # The opening's close
  # ==========================================================================

  describe "the opening's close" do
    test "ends the channel with the protocol's closing code, refusing nothing" do
      [closing] = for %{"name" => "closing", "code" => code} <- vectors()["close_codes"], do: code
      disconnect = CyfrWeb.LiveInstances.disconnect()

      assert {:stop, :normal, {^closing, "closing"}, %{closed: false}} =
               DeviceChannel.handle_info(disconnect, channel())
    end
  end

  # ==========================================================================
  # The sequence
  # ==========================================================================

  describe "connect and proof" do
    test "connect is answered with a connect challenge bound to this home, the certificate and the client",
         %{glass: glass} do
      state = channel()
      before = System.system_time(:millisecond)

      assert {:reply, :ok, {:text, json}, state} = send_frame(state, connect_message(glass))

      assert {:ok, {:challenge, %{challenge: %Challenge{} = challenge}}} =
               Device.decode(Jason.decode!(json), :home)

      assert challenge.purpose == :connect
      # This home as certificates name it.
      assert challenge.home == Sanctum.private_address(Arca.Test.SuiteBoot.instance())
      assert challenge.athanor == glass.cert.athanor
      assert challenge.client_id == glass.client_id
      assert challenge.device_key == glass.pub
      assert byte_size(challenge.nonce) == Challenge.nonce_bytes()
      assert challenge.expires_at >= before + Challenge.lifetime_ms()
      assert state.challenge == challenge
      assert state.connect == %{client_id: glass.client_id, certificate: glass.cert}

      # The connect is no admission: it records nothing.
      assert decisions_of(state.ctx.request_id) == []
      refute state.closed
    end

    # A sleep moves the computer's clock at once and Erlang's up to a minute
    # later. A second VM whose computer's clock jumps ahead under it, as a
    # sleep makes it, is that minute.
    test "a challenge dated just after the computer's sleep is answered in time" do
      dir = Path.join(System.tmp_dir!(), "device-clock-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      shim = Path.join(dir, "jumped_clock.so")
      source = Path.expand("../../support/jumped_clock.c", __DIR__)

      assert {_, 0} =
               System.cmd("cc", ["-shared", "-fPIC", "-o", shim, source],
                 env: for({name, _} <- System.get_env(), name != "PATH", do: {name, nil})
               )

      ahead = Path.join(dir, "ahead")
      File.write!(ahead, "0")

      # Linked: the second VM ends with the test.
      {:ok, vm, _node} =
        :peer.start_link(%{
          connection: :standard_io,
          args: Enum.flat_map(:code.get_path(), &[~c"-pa", &1]),
          env: [
            {~c"LD_PRELOAD", String.to_charlist(shim)},
            {~c"JUMPED_CLOCK", String.to_charlist(ahead)}
          ]
        })

      {pub, private} = :crypto.generate_key(:eddsa, :ed25519)

      answered = fn clock ->
        {:ok, challenge} =
          Challenge.new(
            purpose: :connect,
            home: "https://cyfr.example.com",
            athanor: "ath_1",
            client_id: "pcl_1",
            device_key: pub,
            nonce: :crypto.strong_rand_bytes(Challenge.nonce_bytes()),
            now: clock.()
          )

        now = :peer.call(vm, Sanctum.DeviceCerts, :now, [])
        Proof.verify(Proof.sign(challenge, private), challenge, now)
      end

      gap = fn ->
        :peer.call(vm, System, :os_time, [:millisecond]) -
          :peer.call(vm, System, :system_time, [:millisecond])
      end

      # Erlang takes up a jump in one step, at a check of its own that may
      # land at any moment. A jump it took up before the control's gap was
      # read leaves no gap, and the clock is put further ahead and read
      # again; a gap still there was there through the control.
      {result, control} =
        Enum.reduce_while(1..5, nil, fn tries, _ ->
          File.write!(ahead, Integer.to_string(114 * tries))
          result = answered.(fn -> :peer.call(vm, Sanctum.DeviceCerts, :now, []) end)
          control = answered.(fn -> :peer.call(vm, System, :system_time, [:millisecond]) end)
          if gap.() > 100_000, do: {:halt, {result, control}}, else: {:cont, nil}
        end)

      assert result == :ok
      # The control: the two clocks are apart there.
      assert control == {:error, :expired}
    end

    test "one clock dates a connection's challenge and checks its answer", %{glass: glass} do
      test = self()
      relay = spawn_link(fn -> relay_to(test) end)
      session = :trace.session_create(:device_clock, relay, [])
      on_exit(fn -> :trace.session_destroy(session) end)
      :trace.process(session, test, true, [:call])
      read = [{:_, [], [{:message, {:caller}}, {:return_trace}]}]
      assert :trace.function(session, {Sanctum.DeviceCerts, :now, 0}, read, [:local]) == 1

      {state, challenge} = connected(glass)
      assert {[{DeviceChannel, _, _}], [dated]} = clock_reads(session)
      assert challenge.expires_at == dated + Challenge.lifetime_ms()

      assert {:push, [{:text, _standing}], state} =
               send_frame(state, proof_message(challenge, glass))

      # The proof's arrival is checked by it (not only the expiry armed after).
      {readers, _times} = clock_reads(session)
      assert {DeviceChannel, :receive_message, 2} in readers
      assert {Sanctum.DeviceCerts, :verify_connect, 4} in readers

      assert {:reply, :ok, {:text, json}, state} =
               send_frame(state, Device.encode({:renew, %{client_id: glass.client_id}}))

      {:ok, {:challenge, %{challenge: renewal}}} = Device.decode(Jason.decode!(json), :home)
      assert {[{DeviceChannel, _, _}], [dated]} = clock_reads(session)
      assert renewal.expires_at == dated + Challenge.lifetime_ms()

      assert {:push, [{:text, _certificate}, {:text, _standing}], _renewed} =
               send_frame(state, proof_message(renewal, glass))

      {readers, _times} = clock_reads(session)
      assert {DeviceChannel, :receive_message, 2} in readers
      assert {Sanctum.DeviceCerts, :verify_connect, 4} in readers
    end

    test "each connection draws its own nonce", %{glass: glass} do
      {_state, first} = connected(glass)
      {_state, second} = connected(glass)
      refute first.nonce == second.nonce
    end

    test "a proof under a key the client's row does not store is refused", %{glass: glass} do
      stranger = stranger(glass)
      {state, challenge} = connected(stranger)
      state = assert_refused(send_frame(state, proof_message(challenge, stranger)), 4401)
      assert is_nil(state.client)
    end

    test "a certificate this CYFR did not sign is renewed, never stood on", %{glass: glass} do
      {_key, private} = :crypto.generate_key(:eddsa, :ed25519)
      forged = %{glass | cert: DeviceCert.sign(glass.cert, private)}
      {state, challenge} = connected(forged)
      state = assert_refused(send_frame(state, proof_message(challenge, forged)), 4408)
      assert is_nil(state.client)
    end
  end

  describe "a verified proof" do
    setup [:seated]

    test "sets the client, clears the challenge, cancels the deadline and answers standing", %{
      session_ctx: session_ctx,
      user: user,
      athanor: athanor
    } do
      device = pair!(session_ctx)
      {state, challenge} = connected(device)
      {_token, deadline_timer} = state.deadline

      assert {:push, [{:text, json}], state} = send_frame(state, proof_message(challenge, device))

      assert {:ok, {:standing, standing}} = Device.decode(Jason.decode!(json), :home)

      assert standing == %{
               client_id: device.client_id,
               athanor: athanor.id,
               expires_at: device.cert.expires_at
             }

      assert %Context{auth_method: :device, origin: :interactive} = state.client
      assert state.client.client_id == device.client_id
      assert {state.client.user_id, state.client.athanor_id} == {user.id, athanor.id}
      assert state.client.request_id == state.ctx.request_id
      assert state.cert == device.cert
      assert is_nil(state.challenge) and is_nil(state.deadline)
      assert Process.read_timer(deadline_timer) == false
      assert {_token, _timer} = state.expiry
      assert {_token, _timer} = state.keepalive
      refute state.closed

      # A proven connection is no admission: nothing is recorded for it.
      assert decisions_of(state.ctx.request_id) == []
    end

    test "each intent is dispatched through the gate under the client's context", %{
      session_ctx: session_ctx,
      user: user,
      athanor: athanor
    } do
      device = pair!(session_ctx)
      state = proven(device)

      assert {:reply, :ok, {:text, json}, state} =
               send_frame(state, intent_message("int_1", "pairing.list", %{}))

      assert {:ok, {:answer, %{id: "int_1", result: %{"clients" => clients}}}} =
               json |> Jason.decode!() |> Device.decode(:home)

      # Beside the passkey the fixture confirmed with, listed as its platform
      # holder, the one device: the gate saw the client itself, the one it
      # lists as the caller's.
      assert [client] = Enum.reject(clients, &(&1["holder_kind"] == "platform"))
      assert client["client_id"] == device.client_id
      assert client["current"] == true

      assert [decision] = decisions_of(state.ctx.request_id)
      assert decision.call_id == state.call_id
      assert {decision.tool, decision.action} == {"pairing", "list"}
      assert decision.admission == "admitted"
      assert {decision.user_id, decision.athanor_id} == {user.id, athanor.id}
    end

    test "a proof under a key the certificate does not name is closed", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      {state, challenge} = connected(device)
      {_other, other_private} = :crypto.generate_key(:eddsa, :ed25519)

      assert_refused(
        send_frame(
          state,
          Device.encode({:proof, %{proof: Proof.sign(challenge, other_private)}})
        ),
        4401
      )
    end
  end

  # ==========================================================================
  # 4403: the client's standing ended
  # ==========================================================================

  describe "4403" do
    setup [:seated]

    test "a revoked client's intent is answered and closed, before any dispatch", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      state = proven(device)

      {:ok, _row} =
        Sanctum.TestContext.confirming(session_ctx, &Sanctum.Pairing.remove(&1, device.client_id))

      {answer, decision} =
        assert_refused_answering(
          send_frame(state, intent_message("int_1", "pairing.list", %{})),
          4403,
          "forbidden"
        )

      assert {:ok, {:answer, %{id: "int_1", error: %{"class" => "forbidden"}}}} =
               Device.decode(answer, :home)

      # Under the client's identity, naming the operation, never dispatched.
      assert {decision.tool, decision.action} == {"pairing", "list"}
      assert decision.user_id == session_ctx.user_id

      # Its row records what was refused: the message's type, its field
      # names and its argument names.
      assert [row] =
               Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.id == ^decision.call_id))

      assert Jason.decode!(row.input) == %{
               "type" => "intent",
               "field_names" => ["args", "id", "operation"],
               "arg_names" => []
             }
    end

    test "a revoked client's idle channel closes at its next ping", %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      {token, _timer} = state.keepalive

      {:ok, _row} =
        Sanctum.TestContext.confirming(session_ctx, &Sanctum.Pairing.remove(&1, device.client_id))

      assert_refused(
        DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state),
        4403,
        "forbidden",
        :established
      )

      # The decision names what the channel was doing and why it refused,
      # so the person's Activities row has something to act on.
      assert [decision] =
               Enum.filter(decisions_of(state.ctx.request_id), &(&1.admission == "refused"))

      assert {decision.tool, decision.action, decision.reason} ==
               {"device", "keepalive", "This device's pairing was revoked"}
    end

    test "a person denied at the door is refused before new work", %{
      session_ctx: session_ctx,
      user: user
    } do
      device = pair!(session_ctx)
      state = proven(device)

      # The denial archives the person's own athanor.
      {:ok, _} = Sanctum.Tenancy.Users.deny(Arca.Test.SuiteBoot.instance(), user)

      assert_refused_answering(
        send_frame(state, intent_message("int_1", "pairing.list", %{})),
        4403,
        "forbidden"
      )
    end

    for {label, holder} <- [
          {"its person's identity row is gone", :person},
          {"its client names the system principal", "system"},
          {"its client names the seed principal", "_seed"},
          {"its client names a webhook principal", "webhook:wh_holder"},
          {"its client names a made-up id", "github|https://github.com|holder-ghost"}
        ] do
      test "a device whose holder has no identity row, as #{label}, is refused at its next ping",
           %{session_ctx: session_ctx, user: user} do
        device = pair!(session_ctx)
        state = proven(device)
        {token, _timer} = state.keepalive

        # With the row the ping reads the standing again and answers.
        assert {:push, {:ping, ""}, state} =
                 DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state)

        {token, _timer} = state.keepalive

        case unquote(holder) do
          :person ->
            Arca.Repo.delete_all(
              from(p in Arca.Schemas.PersonIdentity, where: p.user_id == ^user.id)
            )

          holder ->
            Arca.Repo.update_all(
              from(c in Arca.Schemas.PairedClient, where: c.id == ^device.client_id),
              set: [user_id: holder]
            )
        end

        assert_refused(
          DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state),
          4403,
          "forbidden",
          :established
        )
      end
    end

    test "a device whose holder's identity row cannot be read keeps its channel: the ping " <>
           "decides nothing",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      {token, _timer} = state.keepalive

      Arca.Repo.query!("ALTER TABLE person_identities RENAME TO person_identities_unavailable")

      assert {:push, {:ping, ""}, state} =
               DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state)

      refute state.closed
    end

    test "a glass whose client is gone is not challenged: it says hello again",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)

      {1, _} =
        Arca.Repo.delete_all(
          from(c in Arca.Schemas.PairedClient, where: c.id == ^device.client_id)
        )

      closed = assert_refused(send_frame(channel(), connect_message(device)), 4401)
      assert [%{reason: reason}] = decisions_of(closed.ctx.request_id)
      assert reason == "This CYFR cannot challenge the device's certificate"
    end

    test "a revoked or suspended client whose certificate expired hears 4403, on an intent and on a new connection",
         %{session_ctx: session_ctx} do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      revoked = pair!(session_ctx)
      suspended = pair!(session_ctx)
      revoked_state = proven(revoked)
      suspended_state = proven(suspended)
      past_expiry(revoked.cert)
      past_expiry(suspended.cert)

      {:ok, _row} =
        Sanctum.TestContext.confirming(
          session_ctx,
          &Sanctum.Pairing.remove(&1, revoked.client_id)
        )

      {1, _} =
        Arca.Repo.update_all(
          from(c in Arca.Schemas.PairedClient, where: c.id == ^suspended.client_id),
          set: [standing: "suspended"]
        )

      for {device, state} <- [{revoked, revoked_state}, {suspended, suspended_state}] do
        assert_refused_answering(
          send_frame(state, intent_message("int_1", "pairing.list", %{})),
          4403,
          "forbidden"
        )

        {state, challenge} = connected(device)
        assert_refused(send_frame(state, proof_message(challenge, device)), 4403, "forbidden")
      end
    end

    test "a revoked client cannot renew", %{session_ctx: session_ctx} do
      device = pair!(session_ctx)

      {:ok, _row} =
        Sanctum.TestContext.confirming(session_ctx, &Sanctum.Pairing.remove(&1, device.client_id))

      {state, challenge} = renewing(device)

      assert_refused(send_frame(state, proof_message(challenge, device)), 4403, "forbidden")
    end
  end

  # ==========================================================================
  # 4408: the certificate to renew
  # ==========================================================================

  describe "4408" do
    setup [:seated]

    test "a certificate expiring during an open channel closes it at expiry", %{
      session_ctx: session_ctx
    } do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      state = proven(device)
      {token, _timer} = state.expiry

      # The timer the channel armed arrives at the certificate's expiry.
      assert_receive {DeviceChannel, :expiry, ^token}, 3_000
      assert System.system_time(:millisecond) >= device.cert.expires_at

      assert_refused(
        DeviceChannel.handle_info({DeviceChannel, :expiry, token}, state),
        4408,
        "unauthenticated",
        :established
      )
    end

    test "a certificate presented at or after its expiry is refused, and an intent after it", %{
      session_ctx: session_ctx
    } do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      state = proven(device)
      past_expiry(device.cert)

      # An intent on the open channel.
      assert_refused_answering(
        send_frame(state, intent_message("int_1", "pairing.list", %{})),
        4408,
        "unauthenticated"
      )

      # A new connection under it.
      {state, challenge} = connected(device)
      assert_refused(send_frame(state, proof_message(challenge, device)), 4408)
    end
  end

  # ==========================================================================
  # Renewal
  # ==========================================================================

  describe "renewal" do
    setup [:seated]

    test "on reconnect, the stored key renews and the replacement is checked before any intent",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      {state, challenge} = renewing(device)

      assert challenge.purpose == :renew
      assert challenge.device_key == device.pub

      assert {:push, [{:text, certificate_json}, {:text, standing_json}], state} =
               send_frame(state, proof_message(challenge, device))

      assert {:ok, {:certificate, %{certificate: renewed}}} =
               Device.decode(Jason.decode!(certificate_json), :home)

      assert {:ok, {:standing, %{expires_at: expires_at}}} =
               Device.decode(Jason.decode!(standing_json), :home)

      assert renewed.client_id == device.client_id
      assert renewed.kid == device.cert.kid
      assert expires_at == renewed.expires_at
      assert state.cert == renewed
      assert %Context{auth_method: :device} = state.client
      assert {:ok, _ctx} = Sanctum.DeviceCerts.verify_request(renewed, state.client)

      # The gate decided the one renewal operation, under the client.
      assert [decision] = decisions_of(state.ctx.request_id)

      assert {decision.tool, decision.action, decision.admission} ==
               {"pairing", "renew", "admitted"}

      # Intents are admitted under the replacement.
      assert {:reply, :ok, {:text, _json}, _state} =
               send_frame(state, intent_message("int_1", "pairing.list", %{}))
    end

    # A completed renewal is read by what its entry requires: handed the
    # least answer `pairing.renew` declares, the channel refuses the
    # replacement under its own decision rather than standing on it or
    # failing. The least answer's certificate is null, which is what a
    # read of an absent field gets too, so this test cannot tell the
    # field the channel reads; the renewal above, which stands on the
    # certificate the handler answers, fails when it reads another.
    test "a renewal answered its least answer refuses a replacement it cannot verify",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      {state, challenge} = renewing(device)

      answer =
        Cyfr.Test.LeastAnswers.serve(Sanctum.Provider, fn ->
          send_frame(state, proof_message(challenge, device))
        end)

      assert :stop = elem(answer, 0)
      assert {_code, _class} = elem(answer, 2)
      state = elem(answer, tuple_size(answer) - 1)
      assert_closed(state)
    end

    test "on a verified channel the glass renews under the certificate it stands under", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      state = proven(device)
      {expiry_token, _timer} = state.expiry

      assert {:reply, :ok, {:text, json}, state} =
               send_frame(state, Device.encode({:renew, %{client_id: device.client_id}}))

      {:ok, {:challenge, %{challenge: challenge}}} = Device.decode(Jason.decode!(json), :home)
      assert challenge.purpose == :renew

      assert {:push, [{:text, _certificate}, {:text, _standing}], renewed} =
               send_frame(state, proof_message(challenge, device))

      refute renewed.cert == device.cert
      refute match?({^expiry_token, _}, renewed.expiry)

      # The proof is answered once: replayed, it finds no challenge held.
      assert_refused(
        send_frame(renewed, proof_message(challenge, device)),
        4401,
        "unauthenticated",
        :established
      )
    end

    test "a replacement that fails its check records its refusal, then closes", %{
      session_ctx: session_ctx
    } do
      # A replacement lives a second, and its issuance is held past that
      # before the channel checks it: the check finds it expired.
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      {state, challenge} = renewing(device)
      me = self()
      handler = "device-channel-test-hold-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          &__MODULE__.hold_certificate_insert/4,
          me
        )

      on_exit(fn -> :telemetry.detach(handler) end)
      result = send_frame(state, proof_message(challenge, device))
      :telemetry.detach(handler)

      closed = assert_refused(result, 4408)

      # Two decisions for the connection: the gate's admitted renewal, and
      # the refusal of what it issued, under a call id of its own.
      decisions = decisions_of(closed.ctx.request_id)
      assert [renewal] = Enum.filter(decisions, &(&1.admission == "admitted"))
      assert {renewal.tool, renewal.action} == {"pairing", "renew"}
      refute renewal.call_id == closed.call_id
    end

    test "an ordinary intent naming pairing.renew is refused and issues nothing", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      state = proven(device)

      {:ok, challenge} =
        Challenge.new(
          purpose: :renew,
          home: device.cert.audience,
          athanor: device.cert.athanor,
          client_id: device.client_id,
          device_key: device.pub,
          nonce: :crypto.strong_rand_bytes(Challenge.nonce_bytes()),
          now: System.system_time(:millisecond)
        )

      intent =
        intent_message("int_renew", "pairing.renew", %{
          "client_id" => device.client_id,
          "device_key" => Base.url_encode64(device.pub, padding: false),
          "proof" => Proof.encode(Proof.sign(challenge, device.private))
        })

      assert {:reply, :ok, {:text, json}, state} = send_frame(state, intent)

      assert {:ok, {:answer, %{id: "int_renew", error: %{"class" => "forbidden"}}}} =
               json |> Jason.decode!() |> Device.decode(:home)

      refute state.closed
      assert state.cert == device.cert

      assert [_first] =
               Arca.Repo.all(
                 from(c in Arca.Schemas.DeviceCertificate,
                   where: c.paired_client_id == ^device.client_id
                 )
               )
    end

    test "a replayed renewal proof on a new connection answers no challenge", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      {state, challenge} = renewing(device)
      assert {:push, _frames, _state} = send_frame(state, proof_message(challenge, device))

      assert_refused(send_frame(channel(), proof_message(challenge, device)), 4401)
    end

    test "a connect proof is not a renewal proof", %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      {state, challenge} = renewing(device)
      as_connect = %{challenge | purpose: :connect}

      assert_refused(send_frame(state, proof_message(as_connect, device)), 4401)
    end

    test "a renewal naming no certificate names nothing to challenge" do
      state = channel()

      assert_refused(
        send_frame(state, Device.encode({:renew, %{client_id: "pcl_" <> Ecto.UUID.generate()}})),
        4401
      )
    end
  end

  # ==========================================================================
  # Keepalive
  # ==========================================================================

  describe "a device of an account past its freshness bound" do
    @describetag :account
    setup [:account, :enrolled]

    test "on a public CYFR with the directory unreachable it pauses: closed 1013 unavailable, the pairing standing",
         %{device: device, user: user, dir: dir, account: account} do
      Cyfr.Test.SanctumValues.exposure!(:public)
      state = proven(device)
      {token, _timer} = state.keepalive

      DirectoryServer.Server.stop(dir.server)

      {1, _} =
        Arca.Repo.update_all(
          from(h in Arca.Schemas.DirectoryHead, where: h.identifier == ^account.identifier),
          set: [verified_at: DateTime.add(DateTime.utc_now(), -400, :second)]
        )

      assert_refused(
        DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state),
        1013,
        "unavailable",
        :established
      )

      assert {:ok, clients} =
               Arca.PairedClients.list(Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
                 user_id: user.id,
                 standing: :all
               )

      assert [%{standing: "active"}] = Enum.filter(clients, &(&1.id == device.client_id))
    end
  end

  describe "keepalive" do
    setup [:seated]

    test "after a proof the channel pings every 30 seconds, reading the standing again", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      state = proven(device)
      {token, timer} = state.keepalive
      remaining = Process.read_timer(timer)
      assert remaining > 29_000 and remaining <= 30_000

      assert {:push, {:ping, ""}, state} =
               DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state)

      {next, next_timer} = state.keepalive
      refute next == token
      assert Process.read_timer(next_timer) > 29_000
      refute state.closed

      # A stale ping decides nothing.
      assert DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state) == {:ok, state}
    end

    test "no ping is armed before a proof", %{glass: glass} do
      {state, _challenge} = connected(glass)
      assert is_nil(state.keepalive) and is_nil(state.expiry)
    end
  end

  describe "a protected device's sessions" do
    setup [:seated]

    # A paired device made protected, as an enrollment records it.
    defp protected!(session_ctx) do
      device = pair!(session_ctx)

      {1, _} =
        Arca.Repo.update_all(
          from(p in Arca.Schemas.PairedClient, where: p.id == ^device.client_id),
          set: [holder_kind: "chip", display_name: "Kitchen box"]
        )

      device
    end

    defp unlock!(state, device) do
      {:reply, :ok, {:text, json}, state} =
        send_frame(state, intent_message("u1", "session.unlock", %{}))

      %{"result" => %{"challenge" => challenge}} = Jason.decode!(json)
      {:ok, challenge} = Challenge.decode(challenge)
      proof = Proof.encode(Proof.sign(challenge, device.private))

      {:reply, :ok, {:text, json}, state} =
        send_frame(state, intent_message("u2", "session.unlock", %{"proof" => proof}))

      %{"result" => %{"ticket" => ticket, "session_id" => session_id}} = Jason.decode!(json)
      {state, ticket, session_id}
    end

    defp standing_report,
      do: Device.encode({:capabilities, %{capabilities: ["root_encrypted", "data_encrypted"]}})

    test "an unlock reserves its session on the channel, which its standing report slides and its end ends",
         %{session_ctx: session_ctx} do
      device = protected!(session_ctx)
      state = proven(device)
      {state, ticket, session_id} = unlock!(state, device)
      assert state.sessions == [session_id]

      {:ok, %{token: token}} =
        Sanctum.DeviceUnlock.redeem(Arca.Test.SuiteBoot.instance(), ticket, :loopback, nil)

      before = Arca.Repo.get!(Arca.Schemas.Session, session_id).expires_at
      # sleep-ok: the clock ticks so the slide's expiry comes after the one read before it
      Process.sleep(5)

      assert {:ok, state} = send_frame(state, standing_report())

      assert state.sessions == [session_id]
      slid = Arca.Repo.get!(Arca.Schemas.Session, session_id).expires_at
      assert DateTime.compare(slid, before) == :gt

      DeviceChannel.terminate(:normal, state)
      assert Arca.Repo.get(Arca.Schemas.Session, session_id) == nil

      assert {:error, :invalid_session} =
               Sanctum.Session.load(Arca.Test.SuiteBoot.instance(), token, :screen)
    end

    # A completed unlock is read by what its entry requires: handed the
    # least ticket `session.unlock` declares (`Cyfr.Test.LeastAnswers`),
    # the channel keeps the session it names for its reports and its end.
    test "an unlock answered its least ticket keeps the session it names",
         %{session_ctx: session_ctx} do
      device = protected!(session_ctx)
      state = proven(device)
      [tool] = Enum.filter(Sanctum.Provider.tools(), &(&1.name == "session"))
      unlock = Enum.find(tool.operations, &(&1.action == "unlock"))
      %{session_id: session_id} = Prima.Operation.example_answer(unlock, "ticket", :least)

      {:reply, :ok, {:text, json}, state} =
        Cyfr.Test.LeastAnswers.serve(Sanctum.Provider, %{"session.unlock" => "ticket"}, fn ->
          send_frame(state, intent_message("u1", "session.unlock", %{"proof" => %{}}))
        end)

      assert %{"result" => %{"session_id" => ^session_id}} = Jason.decode!(json)
      assert state.sessions == [session_id]
    end

    test "a channel that stays open but stops reporting slides nothing, and its session ends at the bound",
         %{session_ctx: session_ctx} do
      device = protected!(session_ctx)
      {state, ticket, session_id} = unlock!(proven(device), device)

      {:ok, %{token: token}} =
        Sanctum.DeviceUnlock.redeem(Arca.Test.SuiteBoot.instance(), ticket, :loopback, nil)

      # The device was last heard now; its session ends a second later
      # unless it reports again.
      soon = DateTime.add(DateTime.utc_now(), 1, :second)

      Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.id == ^session_id),
        set: [expires_at: soon]
      )

      # The server's own ping fires with no report: the connection is
      # severed but still open until the mount's read timeout.
      {keepalive, _timer} = state.keepalive

      assert {:push, {:ping, ""}, state} =
               DeviceChannel.handle_info({DeviceChannel, :keepalive, keepalive}, state)

      refute state.closed
      assert Arca.Repo.get!(Arca.Schemas.Session, session_id).expires_at == soon

      # sleep-ok: the session's one-second bound (soon, above) passes with no report
      Process.sleep(1_100)

      assert {:error, :invalid_session} =
               Sanctum.Session.load(Arca.Test.SuiteBoot.instance(), token, :screen)
    end

    test "a ticket the channel's end leaves unspent redeems nothing", %{session_ctx: session_ctx} do
      device = protected!(session_ctx)
      {state, ticket, _session_id} = unlock!(proven(device), device)
      DeviceChannel.terminate({:shutdown, :closed}, state)

      assert {:error, :invalid_ticket} =
               Sanctum.DeviceUnlock.redeem(Arca.Test.SuiteBoot.instance(), ticket, :loopback, nil)
    end

    test "the storage report is held for the person's devices, and two states of one volume are refused",
         %{session_ctx: session_ctx} do
      device = protected!(session_ctx)
      state = proven(device)

      report =
        Device.encode({:capabilities, %{capabilities: ["root_unencrypted", "data_encrypted"]}})

      assert {:ok, state} = send_frame(state, report)

      assert %{root: :unencrypted, data: :encrypted} =
               Sanctum.DeviceUnlock.storage(
                 state.client.instance,
                 state.client.athanor_id,
                 device.client_id
               )

      contradictory =
        Device.encode({:capabilities, %{capabilities: ["root_encrypted", "root_unknown"]}})

      assert_refused(send_frame(state, contradictory), 4400, "unauthenticated", :established)
    end
  end

  # ==========================================================================
  # The connect budget
  # ==========================================================================

  describe "the connect budget" do
    setup [:seated]

    test "failed connect proofs spend bounds of their own, and a spent one closes 1013", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)

      # Verified connects from here cost nothing.
      for _ <- 1..25, do: proven(device)

      # Failed ones do: twenty from here spend the connect bound.
      for _ <- 1..20 do
        stranger = stranger(device)
        {state, challenge} = connected(stranger)
        assert_refused(send_frame(state, proof_message(challenge, stranger)), 4401)
      end

      # The next connect finds it spent before anything is challenged, a
      # paired device's among them: closed 1013, with when to retry, and
      # nothing more counted.
      for glass <- [stranger(device), device] do
        assert {:stop, :normal, {1013, "rate_limited; retry_after_s=" <> seconds}, closed} =
                 send_frame(channel(), connect_message(glass))

        assert String.to_integer(seconds) in 1..60
        decision = assert_one_decision(closed, "rate_limited", :none)
        assert decision.reason =~ "from this address or across this CYFR"
        assert_closed(closed)
      end

      # A renewal from the same address is not charged for it: bad
      # connects cannot starve renewals.
      {_state, %Challenge{purpose: :renew}} = renewing(device)
    end

    test "a device past its own budget closes 1013, and the sentence says it was this device's",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)

      # Its own failures, as other members counted them: the address it
      # connects from has spent nothing.
      for _ <- 1..20 do
        :ok =
          Arca.RequestRateWindows.claim(
            Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
            :device_connect_client,
            device.client_id,
            20,
            60_000
          )
      end

      {state, challenge} = connected(device)

      assert {:stop, :normal, {1013, "rate_limited; retry_after_s=" <> seconds}, closed} =
               send_frame(state, proof_message(challenge, device))

      assert String.to_integer(seconds) in 1..60
      decision = assert_one_decision(closed, "rate_limited", :none)
      assert decision.reason =~ "This device has made too many verifications"
      assert_closed(closed)

      # Another device, from the same address, connects.
      proven(pair!(session_ctx))
    end
  end

  # ==========================================================================
  # Refusals: 4401, a connection that has not proven its key
  # ==========================================================================

  # ==========================================================================
  # Streams
  # ==========================================================================

  describe "streams" do
    setup [:seated]

    test "streams.open is admitted by the gate's stream entry, answered with its grant, and each fact is an event",
         %{session_ctx: session_ctx, user: user} do
      device = pair!(session_ctx)
      state = proven(device)

      {grant_id, grant, state} = open_stream!(state, "s1")

      assert grant.stream == "prompt.changes"
      assert grant.subject == user.id
      assert grant.projection == ["kind", "ref", "fact", "expires_at"]
      # Never later than the certificate it was opened under.
      assert grant.expires_at <= device.cert.expires_at

      # The gate recorded the open, as a stream's.
      assert Enum.any?(
               decisions_of(state.ctx.request_id),
               &(&1.tool == "stream:prompt.changes" and &1.admission == "admitted")
             )

      # A record of the person's opens: its fact arrives as an event under
      # the grant, projected, and never carries the secret or the operation.
      id = asked!(session_ctx)

      {payload, state} = event!(state, grant_id)
      assert payload["kind"] == "confirmation"
      assert payload["ref"] == Prima.Confirmation.ref(id)
      assert payload["fact"] == "opened"
      assert Map.keys(payload) |> Enum.sort() == ["expires_at", "fact", "kind", "ref"]
      refute inspect(payload) =~ id
      refute state.closed
    end

    test "a stream that declares a refresh answers its current state after the grant, at every open",
         %{session_ctx: session_ctx} do
      interactive = %{session_ctx | origin: :interactive}
      record = Opus.Record.new(interactive, "r:local.test:0.1.0", %{}, function: "api#run")
      {:ok, _} = Opus.Record.write_started(interactive, record)
      device = pair!(session_ctx)

      # A first connection, and the reconnect after it: each open is a new
      # admission, and each answers what the stream holds before any fact.
      for {connection, intent} <- [{1, "r1"}, {2, "r2"}] do
        state = proven(device)

        assert {:push, [{:text, answer}, {:text, grant}, {:text, refreshed}], _state} =
                 send_frame(
                   state,
                   intent_message(intent, "streams.open", %{"stream" => "runs.changes"})
                 ),
               "connection #{connection}"

        assert {:answer, %{id: ^intent, result: %{"grant_id" => grant_id}}} = decoded(answer)
        assert {:grant, %{grant_id: ^grant_id, stream: "runs.changes"}} = decoded(grant)
        assert {:event, %{grant_id: ^grant_id, payload: payload}} = decoded(refreshed)

        assert %{"refresh" => true, "kind" => "started", "execution_id" => execution_id} = payload
        assert execution_id == record.id

        assert Map.keys(payload) --
                 ["refresh" | Opus.Providers.Feed.streams() |> runs_projection()] == []
      end
    end

    test "a refused open is answered with its error, and the channel stays open", %{
      session_ctx: session_ctx
    } do
      state = proven(pair!(session_ctx))

      {error, state} =
        answer_error!(
          state,
          intent_message("s1", "streams.open", %{"stream" => "nobody.declares"})
        )

      assert error["class"] == "not_found"
      refute state.closed
      assert state.grants == %{}

      # Arguments that name no stream are refused here, recorded once.
      {error, state} =
        answer_error!(state, intent_message("s2", "streams.open", %{"stream" => 7}))

      assert error["class"] == "invalid_argument"

      {error, state} =
        answer_error!(
          state,
          intent_message("s3", "streams.open", %{"stream" => "prompt.changes", "extra" => 1})
        )

      assert error["class"] == "invalid_argument"
      refute state.closed

      refused = Enum.filter(decisions_of(state.ctx.request_id), &(&1.admission == "refused"))
      assert length(refused) == 3
    end

    test "an intent whose arguments name an action is refused with the one sentence, before anything of the operation",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      refute state.standing

      state =
        for {id, operation, args} <- [
              {"a1", "streams.open", %{"stream" => "prompt.changes", "action" => "open"}},
              {"a2", "streams.open", %{"stream" => "prompt.changes", "action" => "close"}},
              {"a3", "streams.open", %{"stream" => "prompt.changes", "action" => nil}},
              {"a4", "confirmation.pending", %{"action" => "pending"}}
            ],
            reduce: state do
          state ->
            {error, state} = answer_error!(state, intent_message(id, operation, args))

            assert error == %{
                     "class" => "invalid_argument",
                     "message" => "An operation's arguments name no action: its name does."
                   },
                   id

            state
        end

      refute state.closed
      assert state.grants == %{}

      # Each is recorded once, as a refusal before the gate, and nothing
      # reached the gate.
      decisions = decisions_of(state.ctx.request_id)
      assert Enum.all?(decisions, &(&1.admission == "refused"))

      assert Enum.sort(Enum.map(decisions, &{&1.tool, &1.action, &1.refusal_class})) ==
               [
                 {"confirmation", "pending", "invalid_argument"}
                 | List.duplicate({"streams", "open", "invalid_argument"}, 3)
               ]

      # A stream's open subscribes to the person's standing before its
      # standing is read, which is knowing who is calling: a refused second
      # action leaves the channel subscribed exactly as an ordinary
      # malformed open does on a channel of its own.
      fresh = proven(device)
      refute fresh.standing

      {_error, malformed} =
        answer_error!(
          fresh,
          intent_message("a5", "streams.open", %{"stream" => "prompt.changes", "extra" => 1})
        )

      assert state.standing
      assert malformed.standing == state.standing
      assert malformed.grants == state.grants
    end

    test "a revocation announced after a stream's standing read and before its refusal is heard at once",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      user_id = session_ctx.user_id

      # The refusal's own decision event runs in the channel's process
      # after the standing read and before the answer: the handler removes
      # the pairing there, so the revocation is committed and announced in
      # that window, and no intent or ping follows to read the standing
      # again.
      handler = {__MODULE__, :revoke_on_refusal, make_ref()}
      Process.put({__MODULE__, :revoke_on_refusal}, {session_ctx, device.client_id})
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :refused],
          &__MODULE__.revoke_on_refusal/4,
          nil
        )

      {error, state} =
        answer_error!(
          state,
          intent_message("g1", "streams.open", %{"stream" => "prompt.changes", "action" => nil})
        )

      assert error["class"] == "invalid_argument"
      assert_received {:revoked_on_refusal, {:ok, %{standing: "removed"}}}
      refute state.closed

      # Heard only because the channel subscribed before it read.
      assert_receive %Cyfr.Bus.Session{kind: :revoked, user_id: ^user_id} = announcement, 2_000

      assert {:stop, :normal, {4403, "forbidden"}, _frames, %{closed: true}} =
               DeviceChannel.handle_info(announcement, state)
    end

    test "a lapsed certificate closes the channel 4408 at its next intent, a second action in it or not",
         %{session_ctx: session_ctx} do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      state = proven(device)
      past_expiry(device.cert)

      # Knowing who is calling comes before the name is taken apart: the
      # certificate's re-read refuses first, as for any intent.
      for args <- [
            %{"stream" => "prompt.changes", "action" => nil},
            %{"stream" => "prompt.changes"}
          ] do
        assert {:stop, :normal, {4408, "unauthenticated"}, [{:text, json}], closed} =
                 send_frame(state, intent_message("x1", "streams.open", args))

        assert {:answer, %{id: "x1", error: %{"class" => "unauthenticated"}}} = decoded(json)
        assert closed.closed
        # A stream's open subscribes before its standing read, as on main.
        assert closed.standing
        assert closed.grants == %{}
      end
    end

    test "a connection holds at most 16 grants", %{session_ctx: session_ctx} do
      state = proven(pair!(session_ctx))

      state =
        Enum.reduce(1..16, state, fn n, state ->
          {_grant_id, _grant, state} = open_stream!(state, "s#{n}")
          state
        end)

      {error, state} =
        answer_error!(
          state,
          intent_message("s17", "streams.open", %{"stream" => "prompt.changes"})
        )

      assert error["class"] == "rate_limited"
      assert map_size(state.grants) == 16
    end

    test "a stream ends with revoke at its deadline, and the channel stays", %{
      session_ctx: session_ctx
    } do
      device = pair!(session_ctx)
      state = proven(device)
      {grant_id, _grant, state} = open_stream!(state, "s1")
      %{timer: {token, _timer}, forwarder: forwarder} = state.grants[grant_id]
      monitor = Process.monitor(forwarder)

      assert {:push, [{:text, json}], state} =
               DeviceChannel.handle_info({DeviceChannel, {:grant, grant_id}, token}, state)

      assert {:ok, {:revoke, %{client_id: client_id, grant_id: ^grant_id}}} =
               Device.decode(Jason.decode!(json), :home)

      assert client_id == device.client_id
      assert state.grants == %{}
      refute state.closed
      assert_receive {:DOWN, ^monitor, :process, ^forwarder, _reason}, 2_000

      # Nothing of that stream is delivered after its end.
      _id = asked!(session_ctx)

      # Its forwarder is down, and all it sent came before its DOWN.
      refute_received {DeviceChannel, :fact, ^grant_id, _message}
    end

    test "the forwarder hands on only the granted struct, under its grant", %{
      session_ctx: session_ctx
    } do
      state = proven(pair!(session_ctx))
      {grant_id, _grant, state} = open_stream!(state, "s1")
      %{forwarder: forwarder} = state.grants[grant_id]

      fact =
        Cyfr.Bus.Prompt.new(Context.actor(state.client), :confirmation, :opened,
          ref: "rcf_forwarded"
        )

      # In the forwarder's own mailbox, ahead of the granted struct: another
      # bus payload, and the granted payload's fields with no struct.
      send(forwarder, Cyfr.Bus.Ping.new("forwarder-probe"))
      send(forwarder, fact |> Map.from_struct() |> Map.put(:ref, "plain"))
      send(forwarder, fact)

      assert_receive {DeviceChannel, :fact, ^grant_id, ^fact}, 2_000

      # The forwarder reads its mailbox in order, and two processes' messages
      # keep their order: anything it handed on before the fact is here.
      refute_received {DeviceChannel, :fact, _grant, %Cyfr.Bus.Ping{}}
      refute_received {DeviceChannel, :fact, _grant, %{ref: "plain"}}
      assert Process.alive?(forwarder)
    end

    test "on overflow every stream ends with revoke, rather than a fact dropped", %{
      session_ctx: session_ctx
    } do
      state = proven(pair!(session_ctx))
      {first, _grant, state} = open_stream!(state, "s1")
      {second, _grant, state} = open_stream!(state, "s2")

      _id = asked!(session_ctx)
      assert_receive {DeviceChannel, :fact, ^first, message}, 2_000

      # A channel that has fallen this far behind.
      for n <- 1..1_001, do: send(self(), {:backlog, n})

      assert {:push, frames, state} =
               DeviceChannel.handle_info({DeviceChannel, :fact, first, message}, state)

      flush_backlog()

      revoked =
        for {:text, json} <- frames do
          {:ok, {:revoke, %{grant_id: grant_id}}} = Device.decode(Jason.decode!(json), :home)
          grant_id
        end

      assert Enum.sort(revoked) == Enum.sort([first, second])
      assert state.grants == %{}
      refute state.closed
    end

    test "a fact the store cannot vouch for ends its stream with revoke, never dropped unannounced",
         %{session_ctx: session_ctx} do
      bound = Application.get_env(:sanctum, :caller_memo_ttl_ms)
      Application.put_env(:sanctum, :caller_memo_ttl_ms, 0)
      on_exit(fn -> restore_env(:sanctum, :caller_memo_ttl_ms, bound) end)

      state = proven(pair!(session_ctx))
      {grant_id, _grant, state} = open_stream!(state, "s1")

      _id = asked!(session_ctx)
      assert_receive {DeviceChannel, :fact, ^grant_id, message}, 2_000

      # The client's row cannot be read now.
      Arca.Repo.query!("ALTER TABLE paired_clients RENAME TO paired_clients_unavailable")

      assert {:push, [{:text, json}], state} =
               DeviceChannel.handle_info({DeviceChannel, :fact, grant_id, message}, state)

      assert {:revoke, %{grant_id: ^grant_id}} = decoded(json)
      assert state.grants == %{}
      refute state.closed
    end

    test "an admitted open whose forwarder cannot start is answered and its grant revoked; the channel stays",
         %{session_ctx: session_ctx} do
      state = proven(pair!(session_ctx))

      # The supervisor forwarders start under is gone for the moment.
      [{id, _pid, _type, _modules}] =
        Enum.filter(
          Supervisor.which_children(Cyfr.WebSupervisor),
          fn {_id, pid, _type, _modules} ->
            pid == Process.whereis(Emissary.Web.TaskSupervisor)
          end
        )

      :ok = Supervisor.terminate_child(Cyfr.WebSupervisor, id)
      on_exit(fn -> Supervisor.restart_child(Cyfr.WebSupervisor, id) end)

      assert {:push, [{:text, answer}, {:text, revoke}], state} =
               send_frame(
                 state,
                 intent_message("s1", "streams.open", %{"stream" => "prompt.changes"})
               )

      {:ok, _} = Supervisor.restart_child(Cyfr.WebSupervisor, id)

      assert {:answer, %{id: "s1", error: %{"class" => "unavailable"}}} = decoded(answer)
      assert {:revoke, %{grant_id: grant_id}} = decoded(revoke)
      assert "sgr_" <> _ = grant_id
      assert state.grants == %{}
      refute state.closed

      # The channel goes on: the next open is granted.
      {_grant_id, _grant, _state} = open_stream!(state, "s2")
    end

    test "a revoked client's streams are revoked, then its pairing, then the channel closes 4403",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      {grant_id, _grant, state} = open_stream!(state, "s1")
      {token, _timer} = state.keepalive

      {:ok, _row} =
        Sanctum.TestContext.confirming(session_ctx, &Sanctum.Pairing.remove(&1, device.client_id))

      assert {:stop, :normal, {4403, "forbidden"}, frames, state} =
               DeviceChannel.handle_info({DeviceChannel, :keepalive, token}, state)

      assert [
               {:revoke, %{client_id: client_id, grant_id: ^grant_id}},
               {:revoke, pairing}
             ] = Enum.map(frames, fn {:text, json} -> decoded(json) end)

      assert client_id == device.client_id
      assert pairing == %{client_id: device.client_id}
      assert state.closed
      assert state.grants == %{}

      assert [_one] =
               Enum.filter(decisions_of(state.ctx.request_id), &(&1.admission == "refused"))
    end

    test "a standing change heard on the bus ends the streams at once, not at the next ping", %{
      session_ctx: session_ctx,
      user: user
    } do
      state = proven(pair!(session_ctx))
      {grant_id, _grant, state} = open_stream!(state, "s1")

      # The denial archives the person's own athanor, and says so.
      {:ok, _} = Sanctum.Tenancy.Users.deny(Arca.Test.SuiteBoot.instance(), user)

      assert_receive %Cyfr.Bus.AthanorArchived{} = announcement, 2_000

      assert {:stop, :normal, {4403, "forbidden"}, frames, _state} =
               DeviceChannel.handle_info(announcement, state)

      assert [{:revoke, %{grant_id: ^grant_id}}, {:revoke, _pairing}] =
               Enum.map(frames, fn {:text, json} -> decoded(json) end)
    end

    test "over a real WebSocket, an idle stream closes within two seconds of its pairing's revocation",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)

      {:ok, server} =
        start_supervised(
          {Bandit,
           plug: CyfrWeb.Endpoint, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      socket = ws_open(port, "/device/websocket", [])
      on_exit(fn -> :gen_tcp.close(socket) end)

      :ok = ws_send(socket, Jason.encode!(connect_message(device)))
      {1, challenge_json} = ws_recv(socket, two_second_deadline())
      assert {:challenge, %{challenge: challenge}} = decoded(challenge_json)
      :ok = ws_send(socket, Jason.encode!(proof_message(challenge, device)))
      {1, standing_json} = ws_recv(socket, two_second_deadline())
      assert {:standing, _standing} = decoded(standing_json)

      :ok =
        ws_send(
          socket,
          Jason.encode!(intent_message("s1", "streams.open", %{"stream" => "prompt.changes"}))
        )

      {1, answer_json} = ws_recv(socket, two_second_deadline())
      assert {:answer, %{id: "s1", result: %{"grant_id" => grant_id}}} = decoded(answer_json)
      {1, grant_json} = ws_recv(socket, two_second_deadline())
      assert {:grant, %{grant_id: ^grant_id}} = decoded(grant_json)

      # The test invokes no callback: the transport hears the
      # announcement, reads the pairing again and sends every frame itself.
      deadline = two_second_deadline()

      assert {:ok, _row} =
               Sanctum.TestContext.confirming(
                 session_ctx,
                 &Sanctum.Pairing.remove(&1, device.client_id)
               )

      frames = frames_until_close(socket, deadline, [])
      assert List.last(frames) == {8, <<4403::16, "forbidden">>}

      revokes =
        for {1, json} <- frames,
            {:revoke, body} <- [decoded(json)],
            do: body

      assert revokes == [
               %{client_id: device.client_id, grant_id: grant_id},
               %{client_id: device.client_id}
             ]
    end

    test "a revocation landing between a first stream's admission and its grant is still heard, and closes the channel",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)
      state = proven(device)
      handler = {__MODULE__, :revoke_after_admission, make_ref()}
      key = {__MODULE__, :revoke_after_admission}
      Process.put(key, {session_ctx, device.client_id})
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :admitted],
          &__MODULE__.revoke_after_admission/4,
          nil
        )

      deadline = two_second_deadline()
      {grant_id, _grant, state} = open_stream!(state, "s1")
      assert_received {:revoked_after_admission, {:ok, %{standing: "removed"}}}

      assert {:error, :revoked} = Sanctum.DeviceCerts.verify_request(state.cert, state.client)

      refute state.closed
      assert Map.has_key?(state.grants, grant_id)
      user_id = session_ctx.user_id

      # The admission event runs in the channel's process after its
      # standing read and the gate's admission, before the grant is
      # delivered. The revocation's commit and announcement have both
      # completed by then, and no stream fact or intent follows to hide a
      # missing announcement: the channel hears it only because it
      # subscribed to the person's standing before reading it.
      left = max(deadline - System.monotonic_time(:millisecond), 0)
      assert left > 0, "streams.open/revocation exceeded the two-second bound"
      assert_receive %Cyfr.Bus.Session{kind: :revoked, user_id: ^user_id} = announcement, left

      assert {:stop, :normal, {4403, "forbidden"}, _frames, _closed} =
               DeviceChannel.handle_info(announcement, state)
    end

    test "over a real WebSocket, a revocation made during a first stream's admission closes the channel within two seconds",
         %{session_ctx: session_ctx} do
      device = pair!(session_ctx)

      {:ok, server} =
        start_supervised(
          {Bandit,
           plug: CyfrWeb.Endpoint, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      socket = ws_open(port, "/device/websocket", [])
      on_exit(fn -> :gen_tcp.close(socket) end)

      :ok = ws_send(socket, Jason.encode!(connect_message(device)))
      {1, challenge_json} = ws_recv(socket, two_second_deadline())
      assert {:challenge, %{challenge: challenge}} = decoded(challenge_json)
      :ok = ws_send(socket, Jason.encode!(proof_message(challenge, device)))
      {1, standing_json} = ws_recv(socket, two_second_deadline())
      assert {:standing, _standing} = decoded(standing_json)

      handler = {__MODULE__, :revoke_after_socket_admission, make_ref()}
      on_exit(fn -> :telemetry.detach(handler) end)

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :decision, :admitted],
          &__MODULE__.revoke_after_socket_admission/4,
          {session_ctx, device.client_id, self(), handler}
        )

      :ok =
        ws_send(
          socket,
          Jason.encode!(intent_message("s1", "streams.open", %{"stream" => "prompt.changes"}))
        )

      assert_receive {:revoked_after_socket_admission, {:ok, %{standing: "removed"}},
                      committed_at},
                     2_000

      deadline = committed_at + 2_000
      {1, answer_json} = ws_recv(socket, deadline)
      assert {:answer, %{id: "s1", result: %{"grant_id" => grant_id}}} = decoded(answer_json)
      {1, grant_json} = ws_recv(socket, deadline)
      assert {:grant, %{grant_id: ^grant_id}} = decoded(grant_json)

      assert {:ok, clients} =
               Arca.PairedClients.list(Context.actor(session_ctx),
                 user_id: session_ctx.user_id,
                 standing: :all
               )

      assert Enum.any?(clients, &(&1.id == device.client_id and &1.standing == "removed"))
      frames = frames_until_close(socket, deadline, [])
      assert List.last(frames) == {8, <<4403::16, "forbidden">>}
    end

    test "revoking the pairing is announced on the bus, so an idle stream ends within the standing bound, not at the next ping",
         %{session_ctx: session_ctx, user: user} do
      device = pair!(session_ctx)
      state = proven(device)
      {grant_id, _grant, state} = open_stream!(state, "s1")
      user_id = user.id

      {:ok, _row} =
        Sanctum.TestContext.confirming(session_ctx, &Sanctum.Pairing.remove(&1, device.client_id))

      # The ping is 30 s away; a standing change reaches an open stream
      # within 2 s (the caller bound, `Sanctum.Caller.fresh?/1`). The
      # announcement says a device was removed.
      assert_receive %Cyfr.Bus.Session{
                       kind: :revoked,
                       user_id: ^user_id,
                       reason: :device_removed
                     } = announcement,
                     2_000

      assert {:stop, :normal, {4403, "forbidden"}, frames, state} =
               DeviceChannel.handle_info(announcement, state)

      assert [{:revoke, %{grant_id: ^grant_id}}, {:revoke, pairing}] =
               Enum.map(frames, fn {:text, json} -> decoded(json) end)

      assert pairing == %{client_id: device.client_id}
      assert state.closed
    end

    test "a certificate expiring ends its streams with revoke, then closes 4408", %{
      session_ctx: session_ctx
    } do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      state = proven(device)
      {grant_id, grant, state} = open_stream!(state, "s1")
      {token, _timer} = state.expiry

      # The grant ends no later than the certificate.
      assert grant.expires_at <= device.cert.expires_at
      past_expiry(device.cert)

      assert {:stop, :normal, {4408, "unauthenticated"}, frames, state} =
               DeviceChannel.handle_info({DeviceChannel, :expiry, token}, state)

      assert [{:revoke, %{grant_id: ^grant_id}}] =
               Enum.map(frames, fn {:text, json} -> decoded(json) end)

      assert state.closed
    end

    test "after sleeping past its certificate the glass renews before any intent, and opens its streams again",
         %{session_ctx: session_ctx} do
      Sanctum.Test.Settings.put("device_cert_seconds", 1)
      device = pair!(session_ctx)
      past_expiry(device.cert)
      Sanctum.Test.Settings.put("device_cert_seconds", 3600)

      # Woken on a new connection: an intent before the renewal is refused,
      # and nothing is dispatched.
      {state, _challenge} = connected(device)

      assert_refused_answering(
        send_frame(
          state,
          intent_message("i0", "streams.open", %{"stream" => "prompt.changes"})
        )
      )

      # Its expired certificate proves nothing either.
      {state, challenge} = connected(device)
      assert_refused(send_frame(state, proof_message(challenge, device)), 4408)

      # The renewal exchange: the stored key proves, the replacement
      # verifies, and only then is a stream opened.
      {state, challenge} = renewing(device)

      assert {:push, [{:text, certificate}, {:text, standing}], state} =
               send_frame(state, proof_message(challenge, device))

      assert {:certificate, %{certificate: renewed}} = decoded(certificate)
      assert {:standing, _} = decoded(standing)
      assert renewed.expires_at > device.cert.expires_at

      {_grant_id, grant, _state} = open_stream!(state, "s1")
      assert grant.expires_at <= renewed.expires_at
    end
  end

  # ==========================================================================
  # The hello: a device's first connection
  # ==========================================================================

  describe "the hello" do
    @describetag :account
    setup [:account]

    test "a device new here is admitted by its hello and connects on the same connection",
         %{account: account, key: key} do
      kid = DirectoryServer.kid(key)
      sent = System.system_time(:millisecond)

      assert {:reply, :ok, {:text, json}, state} =
               send_frame(channel(), hello_message(account, key, {:setup, @token}))

      assert {:sign_in_request, %{request: request}} = decoded(json)
      assert request.purpose == :sign_in
      assert request.audience == Sanctum.private_address(Arca.Test.SuiteBoot.instance())
      assert {:asked, "pcl_" <> _, ^request} = state.hello

      # The wait is the request's own, not the challenge's: what is left of
      # it is the request's life left, read on the clock the channel arms it
      # by, between the hello sent and the timer read, within the
      # millisecond the clock's reading truncates.
      {_token, timer} = state.deadline
      left = Process.read_timer(timer)
      read = System.system_time(:millisecond)
      assert left > Challenge.lifetime_ms()
      assert left <= request.expires_at - sent
      assert left >= request.expires_at - read - 1

      assert {:reply, :ok, {:text, json}, state} =
               send_frame(state, answer_message(request, key))

      assert {:admitted, %{client_id: client_id, certificate: cert, standing: standing}} =
               decoded(json)

      assert state.hello == :admitted
      assert cert.client_id == client_id and cert.kid == kid
      assert cert.identifier == account.identifier

      assert standing == %{
               client_id: client_id,
               athanor: cert.athanor,
               expires_at: cert.expires_at
             }

      # A fresh connection's bound again, for the connect.
      {_token, timer} = state.deadline
      assert Process.read_timer(timer) <= Challenge.lifetime_ms()

      # The holder and the name the hello reported are the client's.
      assert [%{holder_kind: "chip", display_name: "Kitchen box", kid: ^kid}] =
               Arca.Repo.all(from(c in Arca.Schemas.PairedClient, where: c.id == ^client_id))

      # The same connection connects under the new certificate.
      device = device(cert, key)
      assert {:reply, :ok, {:text, json}, state} = send_frame(state, connect_message(device))
      assert {:challenge, %{challenge: challenge}} = decoded(json)
      assert {:push, [{:text, json}], state} = send_frame(state, proof_message(challenge, device))
      assert {:standing, ^standing} = decoded(json)
      assert %Context{auth_method: :device, client_id: ^client_id} = state.client
      refute state.closed

      assert decisions_of(state.ctx.request_id) == []
    end

    test "a second hello, anything but the answer while its request is out, a hello once admitted or after a connect, and an answer with no hello are refused 4401",
         %{account: account, key: key} do
      hello = hello_message(account, key, {:setup, @token})

      {asked, _request} = asked(hello)
      assert_refused(send_frame(asked, hello), 4401)

      for message <- [
            Device.encode({:renew, %{client_id: "pcl_" <> Ecto.UUID.generate()}}),
            Device.encode({:capabilities, %{capabilities: ["display"]}})
          ] do
        {asked, _request} = asked(hello)
        assert_refused(send_frame(asked, message), 4401)
      end

      {asked, request} = asked(hello)
      {admitted, device} = admitted(asked, request, key)
      assert_refused(send_frame(admitted, hello), 4401)

      {connected, _challenge} = connected(device)
      assert_refused(send_frame(connected, hello), 4401)

      assert_refused(send_frame(channel(), answer_message(request, key)), 4401)
    end

    test "its request expired unanswered closes 4401", %{account: account, key: key} do
      {state, _request} = asked(hello_message(account, key, {:setup, @token}))
      {token, _timer} = state.deadline
      assert_refused(DeviceChannel.handle_info({DeviceChannel, :deadline, token}, state), 4401)
    end

    test "a setup token that admits nobody is told so, closes 4401, recorded, with nothing held",
         %{account: account, key: key} do
      result =
        send_frame(channel(), hello_message(account, key, {:setup, String.duplicate("0f", 32)}))

      state = assert_told(result, 4401, "unauthenticated", Prima.Refusal.message(:setup_closed))
      assert is_nil(state.hello)

      # What it is told is the protocol's refused vector, byte for byte once read.
      {:stop, :normal, _close, [{:text, json}], _state} = result
      vector = Enum.find(vectors()["messages"], &(&1["message"]["type"] == "refused"))
      assert Jason.decode!(json) == vector["message"]

      assert Arca.Repo.all(Arca.Schemas.PairedClient) == []
    end

    test "an answer by another key is told so, closes 4401 and pairs nothing", %{
      account: account,
      key: key
    } do
      {state, request} = asked(hello_message(account, key, {:setup, @token}))
      other = :crypto.generate_key(:eddsa, :ed25519)

      assert_told(
        send_frame(state, answer_message(request, other)),
        4401,
        "unauthenticated",
        Prima.Refusal.message(:answer_refused)
      )

      assert Arca.Repo.all(Arca.Schemas.PairedClient) == []
    end

    test "an account closed at its directory is told so and closes 4403", %{
      account: account,
      key: key,
      dir: dir
    } do
      {state, request} = asked(hello_message(account, key, {:setup, @token}))
      DirectoryServer.tombstone(dir.dir, account.identifier)

      assert_told(
        send_frame(state, answer_message(request, key)),
        4403,
        "forbidden",
        Prima.Refusal.message(:identity_gone)
      )

      assert Arca.Repo.all(Arca.Schemas.PairedClient) == []
    end

    # A device its person removed from this CYFR does not come back at its
    # next unlock: its answer is told it was removed here, as the
    # protocol's vector says it, and the channel closes 4403 with nothing
    # paired.
    test "a device its person removed here is told so at its next hello and closes 4403",
         %{account: account, key: key} do
      %{device: device, session_ctx: session_ctx} = enrolled(%{account: account, key: key})

      # Confirmed on the device itself, over its channel, so the person
      # keeps the account its key is on.
      {:error, {:confirmation_required, %{id: id}}} =
        Sanctum.Pairing.remove(session_ctx, device.client_id)

      _state = confirmed!(proven(device), Prima.Confirmation.ref(id), device)

      {:ok, %{standing: "removed"}} =
        Sanctum.Pairing.remove(%{session_ctx | confirmation_id: id}, device.client_id)

      {state, request} = asked(hello_message(account, key, nil))
      result = send_frame(state, answer_message(request, key))

      assert_told(result, 4403, "forbidden", Prima.Refusal.message(:removed_here))

      {:stop, :normal, _close, [{:text, json}], _state} = result

      vector =
        Enum.find(
          vectors()["messages"],
          &(&1["message"]["type"] == "refused" and &1["message"]["error"]["class"] == "forbidden")
        )

      assert Jason.decode!(json) == vector["message"]

      assert Arca.Repo.all(
               from(c in Arca.Schemas.PairedClient,
                 where: c.user_id == ^session_ctx.user_id,
                 select: {c.id, c.standing}
               )
             ) == [{device.client_id, "removed"}]
    end

    # A member that lost its slot while a paired device says hello again
    # writes nothing and pauses: the device is told this CYFR could not
    # check it now and retries, its key never refused.
    test "a returning device whose hello meets a lost slot is told unavailable, closes 1013, standing",
         %{account: account, key: key} do
      %{device: device, session_ctx: session_ctx} = enrolled(%{account: account, key: key})
      {state, request} = asked(hello_message(account, key, nil))

      # This suite claims no slot, so the member's standing is unclaimed
      # before the case and again after it.
      on_exit(fn -> Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed) end)

      # The slot is lost as the pairing reads the person's athanor, right
      # before its enrollment: the answer's earlier steps ran owning it.
      me = self()
      handler = "device-channel-test-lose-slot-#{System.unique_integer([:positive])}"
      :ok = :telemetry.attach(handler, [:arca, :repo, :query], &__MODULE__.lose_slot/4, me)
      on_exit(fn -> :telemetry.detach(handler) end)
      lost = "device-channel-test-lost-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          lost,
          [:cyfr, :sanctum, :decision, :lost],
          fn _event, measurements, metadata, _config ->
            send(me, {:lost, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(lost) end)
      result = send_frame(state, answer_message(request, key))
      :telemetry.detach(handler)
      assert_received :slot_lost
      # The slot is this member's again for what the test reads back.
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)

      # Made without the slot, the refusal writes nothing to the file this
      # member no longer holds: it is counted lost, and no row is written.
      assert_told_unrecorded(result, 1013, "unavailable", Prima.Refusal.message(:unavailable))
      assert_receive {:lost, %{count: 1}, %{stage: :append}}, 1_000

      assert Arca.Repo.all(
               from(c in Arca.Schemas.PairedClient,
                 where: c.user_id == ^session_ctx.user_id,
                 select: {c.id, c.standing}
               )
             ) == [{device.client_id, "active"}]
    end

    # The door's refusal reads as one sentence: the account is not invited.
    test "a person the door does not admit is told they are not invited, and closes 4403",
         %{account: account, key: key, dir: dir} do
      {asked, request} = asked(hello_message(account, key, {:setup, @token}))
      {_admitted, _device} = admitted(asked, request, key)

      # Another account, with no capability, once this CYFR is set up.
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      stranger_key = List.last(stranger.devices)
      {state, request} = asked(hello_message(stranger, stranger_key, nil))

      assert_told(
        send_frame(state, answer_message(request, stranger_key)),
        4403,
        "forbidden",
        Prima.Refusal.message({:not_invited, nil})
      )
    end

    test "an account whose directory does not answer is told so and closes 1013",
         %{account: account, key: key, dir: dir} do
      {state, request} = asked(hello_message(account, key, {:setup, @token}))
      DirectoryServer.Server.stop(dir.server)

      assert_told(
        send_frame(state, answer_message(request, key)),
        1013,
        "unavailable",
        [Prima.Refusal.message(:unavailable), Prima.Refusal.message(:identity_stale)]
      )

      assert Arca.Repo.all(Arca.Schemas.PairedClient) == []
    end

    test "no value of a hello's exchange reaches a log line, a decision or a call row",
         %{account: account, key: key} do
      closed_token = String.duplicate("0f", 32)
      hello = hello_message(account, key, {:setup, @token})

      {{answer, refused, closed}, log} =
        Prima.Test.Env.with_logger([level: :debug], fn ->
          with_log([level: :debug], fn ->
            refused =
              assert_told(
                send_frame(channel(), hello_message(account, key, {:setup, closed_token})),
                4401,
                "unauthenticated",
                Prima.Refusal.message(:setup_closed)
              )

            {asked, request} = asked(hello)
            answer = answer_message(request, key)
            {state, device} = admitted(asked, request, key)
            {:reply, :ok, {:text, json}, state} = send_frame(state, connect_message(device))
            {:challenge, %{challenge: challenge}} = decoded(json)
            {:push, _standing, state} = send_frame(state, proof_message(challenge, device))

            # The hello again, on the verified connection: refused, and
            # recorded under the client.
            closed =
              assert_refused(send_frame(state, hello), 4401, "unauthenticated", :established)

            {answer, refused, closed}
          end)
        end)

      %{"answer" => %{"sig" => sig, "challenge" => challenge}} = answer
      secrets = [@token, closed_token, sig, challenge]
      values = secrets ++ ["Kitchen box", DirectoryServer.kid(key)]

      # Read at debug. The store's own query lines carry the parameters of
      # the rows this CYFR keeps, a client's kid and name among them: the
      # store's write, never a frame. Every other line is read for every
      # value, and every line for what no row keeps.
      assert log =~ "[debug]"

      unqueried =
        log
        |> String.split(~r/\n(?=\d{2}:\d{2}:\d{2}\.\d{3} )/)
        |> Enum.reject(&(&1 =~ ~r/\[debug\] QUERY (OK|ERROR)/))
        |> Enum.join("\n")

      for value <- values, do: refute(unqueried =~ value, "a log line carries #{value}")
      for secret <- secrets, do: refute(log =~ secret, "a query line carries #{secret}")

      # The decisions, and the one call row, the verified client's:
      # the refused hello's type and field names, never a value.
      decisions = decisions_of(refused.ctx.request_id) ++ decisions_of(closed.ctx.request_id)

      assert [row] =
               Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.id == ^closed.call_id))

      stored = inspect({decisions, row}, limit: :infinity, printable_limit: :infinity)
      for value <- values, do: refute(stored =~ value, "a record carries #{value}")

      assert Jason.decode!(row.input) == %{
               "type" => "hello",
               "field_names" => ["admission", "display_name", "holder_kind", "identifier", "kid"]
             }
    end
  end

  # ==========================================================================
  # A hello under an invitation's code
  # ==========================================================================

  # A device given an invitation's link, the CYFR app or a box's screen,
  # brings its code in its hello through the link's tunnel, under its own
  # installation's key, joining (`Sanctum.Link`): the redemption lists that
  # installation, and the connect that follows on the same connection
  # stands. A code no longer good is told so and leaves every invitation as
  # it was. An answer lost before the commit leaves the code to try again;
  # one lost after it is recovered by the same key's hello under the same
  # code, the code spent once.
  describe "a hello under an invitation's code" do
    @describetag :account
    setup [:account, :invited]

    test "a device staying connected after admission frees the next invitation's socket " <>
           "and its key's place",
         %{account: account, key: key, code: code, tunnel_key: tunnel_key, ctx: ctx} do
      instance = Arca.Test.SuiteBoot.instance()
      peer = hex(tunnel_key)
      id = instance.id
      :sys.replace_state(Sanctum.Link, &%{&1 | joining: Map.delete(&1.joining, id)})
      assert Sanctum.Link.admit(instance, peer)

      for _n <- 1..15,
          do: assert(Sanctum.Link.admit(instance, hex(:crypto.strong_rand_bytes(32))))

      refute Sanctum.Link.admit(instance, hex(:crypto.strong_rand_bytes(32)))
      assert :ok = Sanctum.Link.joining_socket(instance, peer, 1, 1)
      assert :ok = Sanctum.Link.track(instance, peer, self())
      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert {:reply, :ok, {:text, _}, _} = send_frame(state, connect_message(device))
      assert {:standing, _} = Sanctum.Link.reach(instance, peer)
      assert {:ok, _} = Sanctum.Invitations.create(ctx, nil)
      next = hex(:crypto.strong_rand_bytes(32))
      assert :joining = Sanctum.Link.reach(instance, next)
      assert :ok = Sanctum.Link.joining_socket(instance, next, 1, 1)
      assert Sanctum.Link.admit(instance, next)
    end

    test "the same device recovers a named admission when the registry is down after commit",
         %{account: account, key: key, ctx: ctx, dir: dir, tunnel_key: tunnel_key} do
      instance = Arca.Test.SuiteBoot.instance()
      peer = hex(tunnel_key)
      Sanctum.Test.RegistryStub.handles!(%{"ada" => account.identifier}, dir.url)
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, nil, "ada")
      hello = hello_message(account, key, {:invitation, code})
      {state, request} = asked(hello, tunneled(peer))
      {_lost, device} = admitted(state, request, key)
      assert {:standing, _} = Sanctum.Link.reach(instance, peer)
      before = invitations()
      Sanctum.Test.RegistryStub.handles!(%{"ada" => :close}, dir.url)
      {state, request} = asked(hello, tunneled(peer))
      assert {:reply, :ok, {:text, json}, _} = send_frame(state, answer_message(request, key))
      assert {:admitted, %{client_id: client}} = decoded(json)
      assert client == device.client_id
      assert invitations() == before
    end

    test "an unreadable registry answer tells the app to retry its invitation",
         %{account: account, key: key, ctx: ctx, tunnel_key: tunnel_key} do
      peer = hex(tunnel_key)
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, nil, "ada")
      before = invitations()
      Sanctum.Test.RegistryStub.start!(fn _ -> {200, "unreadable"} end)
      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      result = send_frame(state, answer_message(request, key))
      assert invitations() == before
      assert elem(result, 2) == {1013, "unavailable"}
    end

    test "through a joining installation admits the device, lists the installation in the " <>
           "new person's athanor, spends the invitation, and its connect then stands",
         %{account: account, key: key, invitation: invitation, code: code, tunnel_key: tunnel_key} do
      peer = hex(tunnel_key)

      # Read at debug: the code, like the setup token, is never a log value.
      {admitted, log} =
        Prima.Test.Env.with_logger([level: :debug], fn ->
          with_log([level: :debug], fn ->
            {state, request} =
              asked(hello_message(account, key, {:invitation, code}), tunneled(peer))

            admitted(state, request, key)
          end)
        end)

      {state, device} = admitted
      assert state.hello == :admitted

      # The connect on the same connection: its peer stands from the commit.
      {:reply, :ok, {:text, json}, _state} = send_frame(state, connect_message(device))
      assert {:challenge, %{challenge: _challenge}} = decoded(json)

      {:ok, user} =
        Sanctum.Tenancy.Users.get_by_identifier(
          Arca.Test.SuiteBoot.instance(),
          account.identifier
        )

      assert device.cert.identifier == account.identifier

      assert [
               %Arca.Schemas.PairedClient{
                 athanor_id: athanor_id,
                 user_id: user_id,
                 source_id: ^peer,
                 tunnel_key: ^tunnel_key,
                 standing: "active"
               }
             ] = installs()

      assert user_id == user.id and athanor_id == device.cert.athanor
      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
      assert log =~ "[debug]"
      refute log =~ code
    end

    # Through a joining installation a code no longer good, or one never
    # issued here, is told it can no longer be used.
    for {name, way, reason} <- [
          {"once used", :used, :invitation_invalid},
          {"once expired", :expired, :invitation_invalid},
          {"once revoked", :revoked, :invitation_invalid},
          {"unknown here", :unknown, :invitation_invalid}
        ] do
      test "#{name} is refused #{reason}, closes 4401 and leaves every invitation as it was",
           %{account: account, key: key, code: code, tunnel_key: tunnel_key} = context do
        {code, info} = refused_way(unquote(way), context, code, hex(tunnel_key))
        before = invitations()
        devices = device_clients()
        listed = installs()

        {state, request} = asked(hello_message(account, key, {:invitation, code}), info)

        assert_told(
          send_frame(state, answer_message(request, key)),
          4401,
          "unauthenticated",
          Prima.Refusal.message(unquote(reason))
        )

        assert invitations() == before
        assert device_clients() == devices
        assert installs() == listed

        assert {:error, :not_found} =
                 Sanctum.Tenancy.Users.get_by_identifier(
                   Arca.Test.SuiteBoot.instance(),
                   account.identifier
                 )
      end
    end

    # The device road takes an invitation through an installation, or at
    # this CYFR's browser address: on the loopback entry, or on the tunnel
    # with no peer, the hello is refused before anything is held, whatever
    # kind of invitation the code is.
    test "on the loopback entry or on the tunnel with no peer, an invitation's code is told " <>
           "as an unknown code is, closes 4401 and is held and redeemed nowhere",
         %{account: account, key: key, code: code, ctx: ctx} do
      {:ok, %{code: named_code}} = Sanctum.Invitations.create(ctx, nil, "ada")
      before = invitations()

      for info <- [transport_info(), tunneled(nil)],
          code <- [code, named_code] do
        state =
          assert_told(
            send_frame(channel(info), hello_message(account, key, {:invitation, code})),
            4401,
            "unauthenticated",
            Prima.Refusal.message(:invitation_invalid)
          )

        assert is_nil(state.hello)
      end

      assert invitations() == before
      assert device_clients() == [] and installs() == []

      assert {:error, :not_found} =
               Sanctum.Tenancy.Users.get_by_identifier(
                 Arca.Test.SuiteBoot.instance(),
                 account.identifier
               )
    end

    # At this CYFR's browser address the same code admits the same person
    # through a browser; the app there redeems it as a browser does, and
    # its device is paired in that redemption. There is no peer, so no
    # installation is listed.
    test "at the browser address an invitation's code admits the device, spends it once, " <>
           "lists no installation, and its connect then stands",
         %{account: account, key: key, invitation: invitation, code: code} do
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})

      # Read at debug: the code is never a log value.
      {admitted, log} =
        Prima.Test.Env.with_logger([level: :debug], fn ->
          with_log([level: :debug], fn ->
            {state, request} =
              asked(
                hello_message(account, key, {:invitation, code}),
                transport_info(%{}, :proxy)
              )

            admitted(state, request, key)
          end)
        end)

      {state, device} = admitted
      assert state.hello == :admitted
      {:reply, :ok, {:text, json}, _state} = send_frame(state, connect_message(device))
      assert {:challenge, %{challenge: _challenge}} = decoded(json)

      {:ok, %{id: user_id}} =
        Sanctum.Tenancy.Users.get_by_identifier(
          Arca.Test.SuiteBoot.instance(),
          account.identifier
        )

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
      assert [%{user_id: ^user_id}] = device_clients()
      assert installs() == []
      refute log =~ code
    end

    # One spend: of two accounts whose apps bring the same code at the
    # browser address, the first answer gets in and the second is told the
    # invitation can no longer be used, nothing of theirs written.
    test "at the browser address two apps under one code: one gets in, the other is told it " <>
           "was used",
         %{account: account, key: key, dir: dir, invitation: invitation, code: code} do
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
      other = DirectoryServer.account!(dir.dir, dir.url)
      other_key = List.last(other.devices)
      info = transport_info(%{}, :proxy)

      {first, first_request} = asked(hello_message(account, key, {:invitation, code}), info)

      {second, second_request} =
        asked(hello_message(other, other_key, {:invitation, code}), info)

      {_state, _device} = admitted(first, first_request, key)

      assert_told(
        send_frame(second, answer_message(second_request, other_key)),
        4401,
        "unauthenticated",
        Prima.Refusal.message(:invitation_invalid)
      )

      {:ok, %{id: user_id}} =
        Sanctum.Tenancy.Users.get_by_identifier(
          Arca.Test.SuiteBoot.instance(),
          account.identifier
        )

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)

      assert {:error, :not_found} =
               Sanctum.Tenancy.Users.get_by_identifier(
                 Arca.Test.SuiteBoot.instance(),
                 other.identifier
               )
    end

    # The name binds at the browser address as at the link, and a deny
    # wins there too: each refusal leaves the invitation unspent.
    test "at the browser address a named invitation refuses another account and a deny " <>
           "refuses its own, the invitation unspent",
         %{account: account, key: key, ctx: ctx, dir: dir, first: first} do
      instance = Arca.Test.SuiteBoot.instance()
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      Sanctum.Test.RegistryStub.handles!(%{"ada" => stranger.identifier}, dir.url)
      {:ok, %{code: named}} = Sanctum.Invitations.create(ctx, nil, "ada")
      info = transport_info(%{}, :proxy)
      before = invitations()

      {state, request} = asked(hello_message(account, key, {:invitation, named}), info)
      result = send_frame(state, answer_message(request, key))
      assert {:stop, :normal, {4403, "forbidden"}, [{:text, json}], _state} = result
      assert {:refused, %{error: %{"message" => sentence}}} = decoded(json)
      assert sentence =~ "This invitation is for @ada"
      assert invitations() == before

      {:ok, %{code: open}} = Sanctum.Invitations.create(ctx, nil)
      before = invitations()

      {:ok, _deny} =
        Sanctum.Door.Store.deny(instance, "identifier", account.identifier, first.id)

      {state, request} = asked(hello_message(account, key, {:invitation, open}), info)
      result = send_frame(state, answer_message(request, key))
      assert {:stop, :normal, {4403, "forbidden"}, [{:text, _json}], _state} = result
      assert invitations() == before
      assert device_clients() == [] and installs() == []
    end

    # A person in this CYFR through a phone's browser who opens the app on
    # another computer and pastes an invitation's browser link is let in
    # there: the one they spent themselves as one they never did, which
    # stays unspent for whom it was meant.
    test "at the browser address a person held here is admitted on another device by the " <>
           "invitation they spent and by one never spent, nothing spent again",
         %{account: account, dir: dir, key: key, ctx: ctx, invitation: invitation, code: code} do
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
      account = DirectoryServer.add_passkey!(dir.dir, account)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)
      info = transport_info(%{}, :proxy)

      assert {:ok, %{user: %{id: user_id}}} =
               page_sign_in(account, {:invitation, hash}, nil, :proxy)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
      {:ok, %{code: unspent}} = Sanctum.Invitations.create(ctx, nil)
      before = invitations()
      account = DirectoryServer.add_device!(dir.dir, account)
      other = List.last(account.devices)

      for {code, key} <- [{code, key}, {unspent, other}] do
        {state, request} = asked(hello_message(account, key, {:invitation, code}), info)
        {state, _device} = admitted(state, request, key)
        assert state.hello == :admitted
      end

      assert invitations() == before
      assert Enum.map(device_clients(), & &1.user_id) == [user_id, user_id]
      assert installs() == []
    end

    # The browser address has one bound on sign-ins begun from an address
    # (`Sanctum.SignIn.request/4`): a device's hello there counts in it as
    # a page's start does, and once it is spent is refused as the page is.
    test "at the browser address a device's hello is refused once that address's sign-in " <>
           "starts are spent, as the page's start is",
         %{account: account, key: key} do
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
      Prima.Test.RateLimiter.reset!()
      on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
      info = transport_info(%{}, :proxy)
      source = Sanctum.ClientIp.from_connect_info(info.connect_info)
      for _ <- 1..30, do: Prima.RateLimiter.check({:sign_in, source}, 30, 60_000)

      assert {:stop, :normal, {_code, _close}, [{:text, json}], _state} =
               send_frame(channel(info), hello_message(account, key, nil))

      assert {:refused, %{error: %{"class" => "rate_limited", "message" => sentence}}} =
               decoded(json)

      assert sentence == "Too many sign-ins from here. Try again in a minute."
      assert device_clients() == []
    end

    # Whoever comes in by a chat's invitation in the app lands in that
    # chat, as a browser's sign-in by it does (`PrismWeb.LoginLive.landing/3`):
    # the first session the device's next unlock opens is the chat's page,
    # where the person sits, and every later one CYFR's.
    test "a device that comes in by a chat's invitation opens its first session on that chat",
         %{account: account, key: key, ctx: ctx, tunnel_key: tunnel_key} do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, thread} = Sanctum.SharedThreads.create(instance, ctx.user_id, "Orders")
      {:ok, %{code: code}} = Sanctum.Invitations.create(ctx, thread.id)

      {state, request} =
        asked(hello_message(account, key, {:invitation, code}), tunneled(hex(tunnel_key)))

      {_state, device} = admitted(state, request, key)
      assert landings(device) == [chat_of(account, thread.id), "/"]
    end

    # Somebody already in, who sits in the chat, opens the app by that
    # chat's invitation, spent by them: the app opens on the chat by the
    # same rule; an invitation of no chat opens on CYFR, and stays unused.
    test "a person in the chat who opens the app by its spent invitation lands in the chat; " <>
           "an invitation of no chat lands on CYFR, unused",
         %{account: account, dir: dir, key: key, ctx: ctx, tunnel_key: tunnel_key} do
      instance = Arca.Test.SuiteBoot.instance()
      account = DirectoryServer.add_passkey!(dir.dir, account)
      {:ok, thread} = Sanctum.SharedThreads.create(instance, ctx.user_id, "Orders")
      {:ok, %{code: chat_code}} = Sanctum.Invitations.create(ctx, thread.id)
      {:ok, hash} = Sanctum.Invitations.code_hash(chat_code)
      peer = hex(tunnel_key)
      assert {:ok, _signed_in} = page_sign_in(account, {:invitation, hash}, peer)

      {state, request} =
        asked(hello_message(account, key, {:invitation, chat_code}), tunneled(peer))

      {_state, device} = admitted(state, request, key)
      assert landings(device) == [chat_of(account, thread.id), "/"]

      {:ok, %{invitation: open, code: open_code}} = Sanctum.Invitations.create(ctx, nil)
      account = DirectoryServer.add_device!(dir.dir, account)
      other = List.last(account.devices)

      {state, request} =
        asked(hello_message(account, other, {:invitation, open_code}), tunneled(peer))

      {_state, device} = admitted(state, request, other)
      assert landings(device) == ["/", "/"]
      assert %{redeemed_by: nil} = Arca.Repo.get!(Arca.Schemas.Invitation, open.id)
    end

    # Decided (#4406): the device road admits no one the page's road at the
    # same entry refuses. A browser invitation's code through the tunnel
    # with the peer of an installation standing on its install row is
    # taken, as the page reached through that tunnel takes it: the device
    # is issued through that row, and the redemption lists no installation,
    # as the page's lists none.
    test "an invitation's code through the tunnel with a standing installation's peer " <>
           "admits the device through that installation, spends it and lists no installation",
         %{account: account, key: key, ctx: ctx, first: first} do
      install_key = :crypto.strong_rand_bytes(32)
      # The installation's person, whom the door admits.
      Sanctum.Test.People.admit!(first.id)

      {:ok, install} =
        Arca.PairedClients.record_install(
          Prima.Actor.in_athanor(
            Arca.Test.SuiteBoot.instance(),
            Sanctum.Test.People.athanor!(first.id).id
          ),
          %{user_id: first.id, tunnel_key: install_key}
        )

      peer = hex(install_key)
      assert Sanctum.Link.reach(Arca.Test.SuiteBoot.instance(), peer) == {:standing, install.id}
      {:ok, %{invitation: browser, code: code}} = Sanctum.Invitations.create(ctx, nil)
      listed = installs()

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert state.hello == :admitted

      {:ok, %{id: user_id}} =
        Sanctum.Tenancy.Users.get_by_identifier(
          Arca.Test.SuiteBoot.instance(),
          account.identifier
        )

      assert [%{user_id: ^user_id, id: client_id}] = device_clients()
      assert client_id == device.client_id

      assert %{via: via} =
               Arca.Repo.get_by!(Arca.Schemas.DeviceCertificate, paired_client_id: client_id)

      assert via == install.id
      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, browser.id)
      assert installs() == listed
    end

    test "a person this CYFR holds is admitted on a new device by it through its installation, " <>
           "which is listed in their athanor, and it is spent",
         %{account: account, dir: dir, invitation: invitation, code: code, tunnel_key: tunnel_key} =
           context do
      user = held!(context)
      account = DirectoryServer.add_device!(dir.dir, account)
      key = List.last(account.devices)
      peer = hex(tunnel_key)

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert state.hello == :admitted
      athanor_id = device.cert.athanor
      user_id = user.id

      assert [
               %Arca.Schemas.PairedClient{
                 athanor_id: ^athanor_id,
                 user_id: ^user_id,
                 tunnel_key: ^tunnel_key,
                 standing: "active"
               }
             ] = installs()

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
    end

    # A redemption refused for its installation is final, told as a newcomer
    # is told it, so the application drops the code; nothing is spent.
    for {name, refused, code_class} <- [
          {"removed from the list", :install_removed, {4401, "unauthenticated"}},
          {"with no space of its person's here", :not_standing, {4403, "forbidden"}}
        ] do
      test "a person this CYFR holds, through an installation #{name}, is refused " <>
             "#{refused} with the invitation unspent",
           %{account: account, key: key, code: code, tunnel_key: tunnel_key} = context do
        refused_install!(unquote(refused), context)
        before = invitations()
        devices = device_clients()
        listed = installs()
        {close, class} = unquote(code_class)

        {state, request} =
          asked(hello_message(account, key, {:invitation, code}), tunneled(hex(tunnel_key)))

        assert_told(
          send_frame(state, answer_message(request, key)),
          close,
          class,
          Prima.Refusal.message(unquote(refused))
        )

        assert invitations() == before
        assert device_clients() == devices
        assert installs() == listed
      end
    end

    # A person offered both ways for this CYFR (the app on macOS or
    # Windows) has the code at the page and at the shell alike: whichever
    # redeems it first wins, and the other finds a person this CYFR holds.
    test "the page's redemption first, then the same person's hello carrying the spent " <>
           "code, admits the device as a person held here, through the page's installation",
         %{account: account, dir: dir, key: key, invitation: invitation, code: code} = context do
      peer = hex(context.tunnel_key)
      account = DirectoryServer.add_passkey!(dir.dir, account)
      {:ok, hash} = Sanctum.Invitations.code_hash(code)

      assert {:ok, %{user: %{id: user_id}, session_token: _token}} =
               page_sign_in(account, {:invitation, hash}, peer)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
      assert [install] = installs()
      before = invitations()

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert state.hello == :admitted
      assert [%{user_id: ^user_id, id: client_id}] = device_clients()
      assert client_id == device.client_id

      assert %{via: via} =
               Arca.Repo.get_by!(Arca.Schemas.DeviceCertificate, paired_client_id: client_id)

      assert via == install.id
      assert invitations() == before
      assert installs() == [install]
    end

    # As the page's road does today: its page reads a spent code as an
    # invitation that can no longer be used, and a sign-in under it by the
    # person this CYFR holds signs them in.
    test "the hello's redemption first, then the page under the spent code: it reads as an " <>
           "invitation that can no longer be used, and a sign-in under it signs the person in",
         %{account: account, dir: dir, key: key, code: code, tunnel_key: tunnel_key} do
      peer = hex(tunnel_key)
      account = DirectoryServer.add_passkey!(dir.dir, account)

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {_state, _device} = admitted(state, request, key)

      {:ok, %{id: user_id}} =
        Sanctum.Tenancy.Users.get_by_identifier(
          Arca.Test.SuiteBoot.instance(),
          account.identifier
        )

      before = invitations()
      listed = installs()
      {:ok, hash} = Sanctum.Invitations.code_hash(code)

      assert {:error, :invitation_invalid} =
               Sanctum.Invitations.lookup(Arca.Test.SuiteBoot.instance(), code)

      assert {:ok, %{user: %{id: ^user_id}, session_token: _token}} =
               page_sign_in(account, {:invitation, hash}, peer)

      assert invitations() == before
      assert installs() == listed
    end

    test "a joining installation's connect or renewal is refused before any proof, told it " <>
           "is not on the device list",
         %{account: account, key: key, first: first} do
      {:ok, _allow} =
        Sanctum.Door.Store.allow(Arca.Test.SuiteBoot.instance(), "wildcard", "*", first.id)

      device = device(Sanctum.Test.Devices.admitted!(account, key).certificate, key)
      renew = Device.encode({:renew, %{client_id: device.client_id, certificate: device.cert}})

      for message <- [connect_message(device), renew] do
        assert_told(
          send_frame(channel(tunneled(hex(:crypto.strong_rand_bytes(32)))), message),
          4403,
          "forbidden",
          Prima.Refusal.message(:link_refused)
        )
      end
    end

    # The channel of an opening that has just ended reads nothing, as one
    # whose store does not answer: 4403 would end the pairing at the app,
    # 1013 has it come back.
    test "a connect or renewal whose installation could not be read is told to try again, " <>
           "never that it is not on the device list",
         %{account: account, key: key, first: first} do
      {:ok, _allow} =
        Sanctum.Door.Store.allow(Arca.Test.SuiteBoot.instance(), "wildcard", "*", first.id)

      device = device(Sanctum.Test.Devices.admitted!(account, key).certificate, key)
      renew = Device.encode({:renew, %{client_id: device.client_id, certificate: device.cert}})
      ended = Prima.Instance.new_activation()

      for message <- [connect_message(device), renew] do
        state = channel(tunneled(hex(:crypto.strong_rand_bytes(32))))
        state = put_in(state.instance.activation, ended)

        assert {:stop, :normal, {1013, "unavailable"}, [{:text, told}], %{closed: true}} =
                 send_frame(state, message)

        assert {:ok, {:refused, %{error: %{"class" => "unavailable"}}}} =
                 Device.decode(Jason.decode!(told), :home)
      end
    end

    # Remove: "Removing someone's allow signs them out, ending their
    # sessions, API keys and apps here" (door.remove's words).
    test "a device of a person whose allow was removed connects no more, off the link too",
         %{account: account, key: key, first: first} do
      instance = Arca.Test.SuiteBoot.instance()
      {:ok, _allow} = Sanctum.Door.Store.allow(instance, "wildcard", "*", first.id)
      admitted = Sanctum.Test.Devices.admitted!(account, key)
      device = device(admitted.certificate, key)
      :ok = Sanctum.Door.Store.switch_off(instance)
      {:ok, own} = Arca.Doors.find(Prima.Actor.system(instance), "identifier", account.identifier)
      {:ok, _gone} = Sanctum.Door.Store.remove(instance, own.id, "allow")
      {:ok, _walked} = Sanctum.Door.reconcile(instance)
      assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance, admitted.user)

      result =
        case send_frame(channel(), connect_message(device)) do
          {:reply, :ok, {:text, json}, state} ->
            {:ok, {:challenge, %{challenge: challenge}}} =
              Device.decode(Jason.decode!(json), :home)

            send_frame(state, proof_message(challenge, device))

          refused ->
            refused
        end

      refute match?({:push, [_standing], _state}, result)
    end

    # A person removed whose app comes back while the CYFR is open to
    # joining reads the door's own answer: Devices, where only a device
    # already in could allow an installation, cannot let them back.
    test "an installation of a person removed is told its person is not invited",
         %{account: account, key: key, code: code, tunnel_key: tunnel_key, ctx: ctx} do
      instance = Arca.Test.SuiteBoot.instance()
      peer = hex(tunnel_key)
      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {_state, device} = admitted(state, request, key)

      {:ok, own} = Arca.Doors.find(Prima.Actor.system(instance), "identifier", account.identifier)
      {:ok, _gone} = Sanctum.Door.Store.remove(instance, own.id, "allow")
      {:ok, _walked} = Sanctum.Door.reconcile(instance)
      {:ok, _open} = Sanctum.Invitations.create(ctx, nil)
      assert Sanctum.Link.reach(instance, peer) == :joining

      {:stop, :normal, _close, [{:text, json}], _state} =
        send_frame(channel(tunneled(peer)), connect_message(device))

      {:ok, {:refused, %{error: %{"message" => sentence}}}} =
        Device.decode(Jason.decode!(json), :home)

      {:ok, person} = Sanctum.Tenancy.Users.get_by_identifier(instance, account.identifier)
      assert sentence == Prima.Refusal.message({:not_invited, person[:namespace]})
      assert sentence =~ "is not invited to this CYFR. Ask whoever runs it for an invitation."
    end

    # Back by an invitation: the installation Remove left is theirs again,
    # through a fresh hello under the new code.
    test "a person removed comes back by an invitation through the installation they had",
         %{account: account, key: key, code: code, tunnel_key: tunnel_key, ctx: ctx} do
      instance = Arca.Test.SuiteBoot.instance()
      peer = hex(tunnel_key)
      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {_state, _device} = admitted(state, request, key)

      {:ok, own} = Arca.Doors.find(Prima.Actor.system(instance), "identifier", account.identifier)
      {:ok, _gone} = Sanctum.Door.Store.remove(instance, own.id, "allow")
      {:ok, _walked} = Sanctum.Door.reconcile(instance)
      {:ok, %{code: again}} = Sanctum.Invitations.create(ctx, nil)
      assert Sanctum.Link.reach(instance, peer) == :joining

      {state, request} = asked(hello_message(account, key, {:invitation, again}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert {:standing, _install} = Sanctum.Link.reach(instance, peer)
      assert {:reply, :ok, {:text, _json}, _state} = send_frame(state, connect_message(device))
    end

    test "a connection lost before its answer leaves the code unspent, and the same key's " <>
           "hello again admits",
         %{account: account, key: key, invitation: invitation, code: code, tunnel_key: tunnel_key} do
      peer = hex(tunnel_key)
      before = invitations()

      # Asked, and the connection gone before the device answered.
      {_lost, _request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      assert invitations() == before
      assert installs() == []

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, _device} = admitted(state, request, key)
      assert state.hello == :admitted
      assert %{redeemed_at: %DateTime{}} = Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)
      assert [_installation] = installs()
    end

    test "an answer lost after the commit is recovered by the same key's hello under the " <>
           "same code: the device admitted, the code spent once, one installation",
         %{account: account, key: key, invitation: invitation, code: code, tunnel_key: tunnel_key} do
      peer = hex(tunnel_key)

      # Admitted, and the admission never reached the device.
      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {_lost, _device} = admitted(state, request, key)

      %{redeemed_by: user_id, redeemed_at: spent} =
        Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)

      [installation] = installs()

      {state, request} = asked(hello_message(account, key, {:invitation, code}), tunneled(peer))
      {state, device} = admitted(state, request, key)
      assert state.hello == :admitted
      assert device.cert.identifier == account.identifier

      assert %{redeemed_by: ^user_id, redeemed_at: ^spent} =
               Arca.Repo.get!(Arca.Schemas.Invitation, invitation.id)

      assert installs() == [installation]
      assert [%{user_id: ^user_id}] = device_clients()
    end

    # The pairing is written in the redemption's transaction, so a device
    # its person removed here stays out, and its invitation unspent.
    test "a device its person removed here is told so, closes 4403, and the invitation stays " <>
           "unspent with its installation listed nowhere",
         %{account: account, key: key, code: code, tunnel_key: tunnel_key} = context do
      user = held!(context)

      [%{id: client_id, athanor_id: athanor_id}] =
        Enum.filter(device_clients(), &(&1.user_id == user.id))

      {:ok, %{standing: "removed"}} =
        Arca.PairedClients.remove(
          Prima.Actor.in_athanor(Arca.Test.SuiteBoot.instance(), athanor_id),
          client_id
        )

      before = invitations()
      devices = device_clients()

      {state, request} =
        asked(hello_message(account, key, {:invitation, code}), tunneled(hex(tunnel_key)))

      assert_told(
        send_frame(state, answer_message(request, key)),
        4403,
        "forbidden",
        Prima.Refusal.message(:removed_here)
      )

      assert invitations() == before
      assert device_clients() == devices
      assert installs() == []
    end
  end

  # ==========================================================================
  # A device of an account confirming
  # ==========================================================================

  describe "a device confirming" do
    @describetag :account
    setup [:account, :enrolled]

    test "reads the preview and the asker, and confirms another client's request by its answer",
         %{device: device, session_ctx: session_ctx} do
      state = proven(device)
      id = asked!(session_ctx)
      ref = Prima.Confirmation.ref(id)

      {%{"confirmations" => entries}, state} =
        answer!(state, intent_message("p1", "confirmation.pending", %{}))

      entry = Enum.find(entries, &(&1["ref"] == ref))
      assert entry["preview"]["operation"] == "vault.create"
      assert entry["asker"]["kind"] == "session"
      assert entry["methods"] == ["device"]
      refute inspect(entries) =~ id

      state = confirmed!(state, ref, device)
      refute state.closed

      # Only the session that asked repeats it, under its secret.
      assert {:ok, _created} =
               Sanctum.Gate.call_external(
                 "vault",
                 %{session_ctx | confirmation_id: id},
                 vault_args("github")
               )
    end

    # While the reserve is depleted `confirmation.pending` answers only the
    # person's records of an action declared `reduces_authority`
    # (`Sanctum.Catalog`), so a device that reconnects then finds the
    # revocation opened while it was away, proves it and lets it be spent,
    # and never sees an ordinary request waiting beside it.
    test "reconnecting while the reserve is depleted, it discovers the revocation opened while it was away, and no other record",
         %{device: device, session_ctx: session_ctx, account: account, dir: dir} do
      away = another_device!(account, dir)

      # Away: the device is offline when both open.
      assert {:error, {:confirmation_required, %{id: away_id}}} =
               revoke(session_ctx, away.client_id)

      ordinary_id = asked!(session_ctx)
      away_ref = Prima.Confirmation.ref(away_id)
      ordinary = Prima.Confirmation.ref(ordinary_id)

      on_exit(fn -> Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :ok) end)
      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :depleted)

      # The reconnect's read of every waiting record finds the revocation
      # alone.
      state = proven(device)

      {%{"confirmations" => [entry]}, state} =
        answer!(state, intent_message("p1", "confirmation.pending", %{}))

      assert entry["ref"] == away_ref
      assert entry["operation"] == "pairing.remove"
      refute inspect(entry) =~ ordinary

      # The ordinary record is not read by its ref either.
      {error, state} =
        answer_error!(
          state,
          intent_message("p2", "confirmation.pending", %{"request" => ordinary})
        )

      assert error["class"] == "unavailable"

      # The revocation is proven on the device, and spent.
      _state = confirmed!(state, away_ref, device)

      assert {:ok, %{standing: "removed"}} =
               revoke(%{session_ctx | confirmation_id: away_id}, away.client_id)
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp decoded(json) do
    {:ok, message} = Device.decode(Jason.decode!(json), :home)
    message
  end

  # Open `prompt.changes` with intent `id`: the grant's id, the grant
  # message, and the channel's state.
  defp open_stream!(state, id) do
    assert {:push, [{:text, answer}, {:text, grant}], state} =
             send_frame(
               state,
               intent_message(id, "streams.open", %{"stream" => "prompt.changes"})
             )

    assert {:answer, %{id: ^id, result: %{"grant_id" => grant_id}}} = decoded(answer)
    assert {:grant, %{grant_id: ^grant_id} = body} = decoded(grant)
    assert Map.has_key?(state.grants, grant_id)
    {grant_id, body, state}
  end

  defp runs_projection(streams),
    do: Enum.find_value(streams, &(&1.name == "runs.changes" && &1.projection))

  # The next fact the grant's forwarder handed the channel, delivered.
  defp event!(state, grant_id) do
    assert_receive {DeviceChannel, :fact, ^grant_id, message}, 2_000

    assert {:push, {:text, json}, state} =
             DeviceChannel.handle_info({DeviceChannel, :fact, grant_id, message}, state)

    assert {:event, %{grant_id: ^grant_id, payload: payload}} = decoded(json)
    {payload, state}
  end

  defp revoke(ctx, client_id),
    do:
      Sanctum.Gate.call_external("pairing", ctx, %{
        "action" => "remove",
        "client_id" => client_id
      })

  defp answer!(state, message) do
    assert {:reply, :ok, {:text, json}, state} = send_frame(state, message)
    assert {:answer, %{result: result}} = decoded(json)
    {result, state}
  end

  defp answer_error!(state, message) do
    assert {:reply, :ok, {:text, json}, state} = send_frame(state, message)
    assert {:answer, %{error: error}} = decoded(json)
    {error, state}
  end

  defp flush_backlog do
    receive do
      {:backlog, _n} -> flush_backlog()
    after
      0 -> :ok
    end
  end

  describe "4401" do
    test "a connect without a proof is closed when its challenge's deadline passes",
         %{glass: glass} do
      {state, _challenge} = connected(glass)
      assert {token, _timer} = state.deadline
      assert_refused(DeviceChannel.handle_info({DeviceChannel, :deadline, token}, state), 4401)
    end

    test "an upgrade that never connects is closed at its deadline" do
      state = channel()
      assert {token, _timer} = state.deadline
      assert_refused(DeviceChannel.handle_info({DeviceChannel, :deadline, token}, state), 4401)
    end

    test "a deadline the connect replaced decides nothing", %{glass: glass} do
      state = channel()
      {stale, _timer} = state.deadline
      {:reply, :ok, _challenge, state} = send_frame(state, connect_message(glass))
      refute match?({^stale, _}, state.deadline)

      assert {:ok, ^state} = DeviceChannel.handle_info({DeviceChannel, :deadline, stale}, state)
      assert DeviceChannel.handle_info(:anything, state) == {:ok, state}
    end

    test "a proof after its challenge expired", %{glass: glass} do
      {state, challenge} = connected(glass)
      expired = %{challenge | expires_at: System.system_time(:millisecond) - 1}
      state = %{state | challenge: expired}

      assert_refused(send_frame(state, proof_message(expired, glass)), 4401)
    end

    test "a proof before any connect", %{glass: glass} do
      {_other, challenge} = connected(glass)
      assert_refused(send_frame(channel(), proof_message(challenge, glass)), 4401)
    end

    test "a second connect", %{glass: glass} do
      {state, _challenge} = connected(glass)
      assert_refused(send_frame(state, connect_message(glass)), 4401)
    end

    test "an intent before a proof is answered with its id and the class, then closed",
         %{glass: glass} do
      # The answer is the protocol's vector for it, byte for byte once read.
      vector =
        Enum.find(
          vectors()["messages"],
          &(&1["name"] == "an answer refusing an intent before its proof")
        )

      for state <- [channel(), elem(connected(glass), 0)] do
        intent = intent_message("int_1", "vault.create", %{"name" => "github"})
        {answer, decision} = assert_refused_answering(send_frame(state, intent))

        assert answer == vector["message"]

        assert {:ok, {:answer, %{id: "int_1", error: %{"class" => "unauthenticated"}}}} =
                 Device.decode(answer, :home)

        assert {decision.tool, decision.action} == {"vault", "create"}
      end
    end

    test "a confirmation from a client with no authenticated person is refused", %{glass: glass} do
      repeated =
        "int_2"
        |> intent_message("vault.create", %{"name" => "github"})
        |> Map.put("confirmation_id", "cnf_" <> Ecto.UUID.generate())

      confirming =
        intent_message("int_3", "confirmation.confirm", %{"ref" => "cnr_1", "assertion" => %{}})

      for message <- [repeated, confirming] do
        {state, _challenge} = connected(glass)
        {answer, _decision} = assert_refused_answering(send_frame(state, message))

        assert {:ok, {:answer, %{error: %{"class" => "unauthenticated"}}}} =
                 Device.decode(answer, :home)
      end
    end

    test "any other message before a proof, a hello's answer with no hello held among them",
         %{glass: glass} do
      answer = Enum.find(vectors()["messages"], &(&1["message"]["type"] == "sign_in_answer"))

      messages = [
        Device.encode({:capabilities, %{capabilities: ["display"]}}),
        Device.encode({:renew, %{client_id: glass.client_id}}),
        answer["message"]
      ]

      for message <- messages do
        assert_refused(send_frame(channel(), message), 4401)
        {state, _challenge} = connected(glass)
        assert_refused(send_frame(state, message), 4401)
      end
    end
  end

  # ==========================================================================
  # Refusals: 4400, a frame the protocol refuses by its shape
  # ==========================================================================

  describe "4400" do
    test "every glass-side refusal of the protocol's vectors" do
      glass_refusals =
        for %{"sender" => "glass", "message" => message} = vector <- vectors()["refusals"],
            do: {vector["name"], message}

      assert length(glass_refusals) > 10

      # A hello naming no display name, and a device answer carrying an
      # identifier.
      names = Enum.map(glass_refusals, &elem(&1, 0))
      assert "a hello naming no display name" in names
      assert "a device answer carrying an identifier" in names

      for {name, message} <- glass_refusals do
        result = send_frame(channel(), message)
        assert match?({:stop, :normal, {4400, "unauthenticated"}, _state}, result), name
        assert_refused(result, 4400)
      end
    end

    test "an intent carrying continuous data, in each field that marks it" do
      for field <- Device.continuous_fields() do
        message =
          "int_1" |> intent_message("vault.create", %{"name" => "github"}) |> Map.put(field, [])

        assert_refused(send_frame(channel(), message), 4400)
      end
    end

    test "an intent whose args are over 64 KiB" do
      filler = String.duplicate("a", 65_537)
      message = intent_message("int_1", "vault.create", %{"filler" => filler})
      assert_refused(send_frame(channel(), message), 4400)
    end

    test "a home's message sent by the glass", %{glass: glass} do
      {_state, challenge} = connected(glass)

      assert_refused(
        send_frame(channel(), Device.encode({:challenge, %{challenge: challenge}})),
        4400
      )
    end

    test "a frame that is not JSON, not an object, or not text", %{glass: glass} do
      json = Jason.encode!(connect_message(glass))

      for {frame, opcode} <- [
            {"{not json", :text},
            {"[]", :text},
            {"null", :text},
            {json, :binary}
          ] do
        assert_refused(DeviceChannel.handle_in({frame, [opcode: opcode]}, channel()), 4400)
      end
    end

    test "a malformed frame after connect", %{glass: glass} do
      {state, _challenge} = connected(glass)
      assert_refused(DeviceChannel.handle_in({"{not json", [opcode: :text]}, state), 4400)
    end

    test "a frame over 131,072 bytes is refused before it is read, however valid", %{glass: glass} do
      # At the bound, a valid connect is read and answered.
      at_bound = padded(connect_message(glass), 131_072)

      assert {:reply, :ok, {:text, _challenge}, _state} =
               DeviceChannel.handle_in({at_bound, [opcode: :text]}, channel())

      # One byte past it, the same connect is refused unread: the decision
      # is the bound's, not a decoding's.
      over = padded(connect_message(glass), 131_073)
      state = assert_refused(DeviceChannel.handle_in({over, [opcode: :text]}, channel()), 4400)

      assert [decision] = decisions_of(state.ctx.request_id)
      assert decision.reason == "The frame is larger than any device protocol message"
      assert is_nil(state.connect)

      # A frame that would never decode is refused for its size all the same.
      junk = String.duplicate("x", 131_073)
      state = assert_refused(DeviceChannel.handle_in({junk, [opcode: :binary]}, channel()), 4400)

      assert [%{reason: "The frame is larger than any device protocol message"}] =
               decisions_of(state.ctx.request_id)
    end
  end

  # ==========================================================================
  # A refusal closes the channel for good
  # ==========================================================================

  describe "after a refusal" do
    test "a frame, the deadline and a frame again record nothing and stop the connection",
         %{glass: glass} do
      state = channel()
      {token, timer} = state.deadline

      closed = assert_refused(DeviceChannel.handle_in({"{}", [opcode: :text]}, state), 4400)

      # The deadline was cancelled with the refusal, and its message, had
      # it already been sent, decides nothing.
      assert Process.read_timer(timer) == false

      assert DeviceChannel.handle_info({DeviceChannel, :deadline, token}, closed) ==
               stopped(closed)

      assert DeviceChannel.handle_in({"{}", [opcode: :text]}, closed) == stopped(closed)

      # Nothing is acted on either: a connect draws no challenge.
      assert send_frame(closed, connect_message(glass)) == stopped(closed)
      assert [_one] = decisions_of(closed.ctx.request_id)
    end

    test "after a refused proof, the connect's deadline, a proof and an intent record nothing",
         %{glass: glass} do
      glass = stranger(glass)
      {state, challenge} = connected(glass)
      {token, timer} = state.deadline

      closed = assert_refused(send_frame(state, proof_message(challenge, glass)), 4401)

      assert Process.read_timer(timer) == false

      assert DeviceChannel.handle_info({DeviceChannel, :deadline, token}, closed) ==
               stopped(closed)

      assert send_frame(closed, proof_message(challenge, glass)) == stopped(closed)

      # An intent after the close draws no answer.
      intent = intent_message("int_9", "vault.create", %{"name" => "github"})
      assert send_frame(closed, intent) == stopped(closed)
      assert [_one] = decisions_of(closed.ctx.request_id)
    end

    test "after the deadline's refusal, the same deadline again records nothing", %{glass: glass} do
      {state, _challenge} = connected(glass)
      {token, _timer} = state.deadline

      closed =
        assert_refused(DeviceChannel.handle_info({DeviceChannel, :deadline, token}, state), 4401)

      assert DeviceChannel.handle_info({DeviceChannel, :deadline, token}, closed) ==
               stopped(closed)

      assert send_frame(closed, connect_message(glass)) == stopped(closed)
      assert [_one] = decisions_of(closed.ctx.request_id)
    end

    test "a ping after the close stops the connection; before it, a ping is only answered" do
      state = channel()
      assert DeviceChannel.handle_control({"", [opcode: :ping]}, state) == {:ok, state}

      closed = assert_refused(DeviceChannel.handle_in({"{}", [opcode: :text]}, state), 4400)

      for opcode <- [:ping, :pong] do
        assert DeviceChannel.handle_control({"", [opcode: opcode]}, closed) == stopped(closed)
      end
    end

    test "a verified channel's refusal cancels its expiry and its ping" do
      session = seated(%{})
      device = pair!(session.session_ctx)
      state = proven(device)
      {_token, expiry} = state.expiry
      {_token, keepalive} = state.keepalive

      closed =
        assert_refused(
          send_frame(state, connect_message(device)),
          4401,
          "unauthenticated",
          :established
        )

      assert Process.read_timer(expiry) == false
      assert Process.read_timer(keepalive) == false
      assert is_nil(closed.expiry) and is_nil(closed.keepalive)
    end

    test "on a real connection, a frame after the refusal ends the connection's process" do
      {:ok, server} =
        start_supervised(
          {Bandit,
           plug: CyfrWeb.Endpoint, scheme: :http, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
      socket = ws_open(port, "/device/websocket", [])

      # A frame the protocol refuses: the close frame, 4400 and its class.
      :ok = ws_send(socket, "{}")
      assert {8, <<4400::16, "unauthenticated">>} = ws_recv(socket)

      # The connection is still open, waiting for the peer's close. A
      # frame after the refusal stops it.
      :ok = ws_send(socket, "{}")
      assert :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}
    end
  end

  # ==========================================================================
  # Helpers
  # ==========================================================================

  # An installation not set up yet, its setup token configured, and an
  # account at a scripted directory with one device key, not yet admitted
  # here.
  defp account(_context) do
    Cyfr.Test.SanctumValues.setup_token!(@token)
    Arca.Repo.delete_all(Arca.Schemas.User)
    tls = DirectoryServer.tls()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
    account = DirectoryServer.account!(dir.dir, dir.url)
    %{account: account, dir: dir, key: List.last(account.devices)}
  end

  # The account's device admitted by its hello under the setup token, in
  # this file's shape, its person, and a session of theirs in their
  # athanor.
  defp enrolled(%{account: account, key: key}) do
    admitted = Sanctum.Test.Devices.admitted!(account, key, {:setup, @token})

    %{
      device: device(admitted.certificate, key),
      user: admitted.user,
      session_ctx: session_of!(admitted.user, admitted.certificate.athanor)
    }
  end

  # A second device of the account, added to its log and admitted by its
  # hello, which the door admits by the identifier setup allowed.
  defp another_device!(account, dir) do
    account = DirectoryServer.add_device!(dir.dir, account)
    key = List.last(account.devices)
    admitted = Sanctum.Test.Devices.admitted!(account, key)
    device(admitted.certificate, key)
  end

  defp device(certificate, {pub, private}),
    do: %{cert: certificate, client_id: certificate.client_id, pub: pub, private: private}

  defp session_of!(user, athanor_id) do
    built =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        email: user[:email],
        provider: "passkey",
        athanor_id: athanor_id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor_id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    ctx
  end

  # A hello of `key`, a device key `account`'s log lists, kept by a chip
  # and named "Kitchen box", under `admission`.
  defp hello_message(account, key, admission) do
    body = %{
      kid: DirectoryServer.kid(key),
      identifier: account.identifier,
      holder_kind: "chip",
      display_name: "Kitchen box"
    }

    body = if admission, do: Map.put(body, :admission, admission), else: body
    Device.encode({:hello, body})
  end

  defp answer_message(request, key),
    do: Device.encode({:sign_in_answer, %{answer: Sanctum.Test.Devices.answer(request, key)}})

  # A new connection's hello, answered: the channel and the request.
  defp asked(hello, info \\ transport_info()) do
    {:reply, :ok, {:text, json}, state} = send_frame(channel(info), hello)
    {:sign_in_request, %{request: request}} = decoded(json)
    {state, request}
  end

  # The answer to a hello's request, admitted: the channel and the device
  # in this file's shape.
  defp admitted(state, request, key) do
    {:reply, :ok, {:text, json}, state} = send_frame(state, answer_message(request, key))
    {:admitted, %{certificate: certificate}} = decoded(json)
    {state, device(certificate, key)}
  end

  # The record `ref` names confirmed over the device's channel: this
  # CYFR's `confirm` request, and the device's answer to it.
  defp confirmed!(state, ref, device) do
    {%{"request" => encoded}, state} =
      answer!(state, intent_message("c1", "confirmation.request", %{"ref" => ref}))

    {:ok, request} = Prima.SignIn.decode(encoded)
    assert request.purpose == :confirm

    answer =
      request
      |> Sanctum.Test.Devices.answer({device.pub, device.private})
      |> Prima.SignIn.DeviceAnswer.encode()

    {confirmed, state} =
      answer!(
        state,
        intent_message("c2", "confirmation.confirm", %{"ref" => ref, "answer" => answer})
      )

    assert confirmed["state"] == "confirmed"
    state
  end

  defp vault_args(name),
    do: %{
      "action" => "create",
      "name" => name,
      "kind" => "api_key",
      "fields" => %{"KEY" => "sk-device-channel"},
      "destination" => %{"hosts" => ["api.example.com"]}
    }

  defp vectors, do: @vectors |> File.read!() |> Jason.decode!()

  # The upgrade as the loopback listener hands it over (`CyfrWeb.Ingress`),
  # its tag among the headers, or as `entry`'s.
  defp transport_info(params \\ %{}, entry \\ :loopback) do
    %{
      endpoint: CyfrWeb.Endpoint,
      transport: :websocket,
      options: [],
      params: params,
      connect_info: %{
        peer_data: %{address: {127, 0, 0, 1}, port: 50_000, ssl_cert: nil},
        x_headers: [{"x-cyfr-ingress", Atom.to_string(entry)}],
        uri: URI.parse("http://localhost/device/websocket")
      }
    }
  end

  # The upgrade as the tunnel listener hands it over: its tag, and the
  # tunnel peer it came through when there is one.
  defp tunneled(peer) do
    info = transport_info(%{}, :tunnel)
    peer_header = if peer, do: [{"x-cyfr-link-peer", peer}], else: []
    update_in(info.connect_info.x_headers, &(&1 ++ peer_header))
  end

  # An upgraded connection, as the transport leaves it after `init/1`.
  defp channel(info \\ transport_info()) do
    {:ok, state} = DeviceChannel.connect(info)
    {:ok, state} = DeviceChannel.init(state)
    state
  end

  # The first person here, a link received from the link service, held
  # by the test's process as the open channel, an invitation the first
  # person made, and the key of the installation of the CYFR app it is
  # brought through, joining while the invitation is open.
  defp invited(_context) do
    first = Sanctum.Test.People.first!()
    on_exit(fn -> Sanctum.Link.changed_all(Arca.Test.SuiteBoot.instance()) end)

    :ok =
      Sanctum.Link.channel_open(
        Arca.Test.SuiteBoot.instance(),
        "cyfr://link/1/4000/device-channel-test"
      )

    tunnel_key = :crypto.strong_rand_bytes(32)
    ctx = admin_of(first.id)

    {:ok, %{invitation: invitation, code: code}} = Sanctum.Invitations.create(ctx, nil, nil)

    %{first: first, ctx: ctx, invitation: invitation, code: code, tunnel_key: tunnel_key}
  end

  # Where each of a device's next two sessions lands: each unlocked on a
  # connection of its own, its ticket spent as the device's browser spends
  # it (`PrismWeb.DeviceUnlockController`).
  defp landings(device) do
    for _session <- 1..2 do
      {_state, ticket, _session_id} = unlock!(proven(device), device)
      redirected_to(post(build_conn(), "/auth/device/complete", %{"ticket" => ticket}), 302)
    end
  end

  # The page of the chat `thread_id` in the athanor of `account`'s person.
  defp chat_of(account, thread_id) do
    instance = Arca.Test.SuiteBoot.instance()
    {:ok, %{id: user_id}} = Sanctum.Tenancy.Users.get_by_identifier(instance, account.identifier)
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get_by_owner(instance, user_id)
    PrismWeb.DesktopLive.chat_path(Sanctum.Tenancy.Athanors.route_slug(athanor), thread_id)
  end

  defp admin_of(user_id),
    do:
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user_id,
        athanor_id: Sanctum.Test.People.athanor!(user_id).id,
        provider: "github",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        platform_admin: true,
        via: :screen
      )

  # The code and the upgrade a refused way of redeeming the invitation
  # comes by, through the joining installation: a code spent by another
  # newcomer at a browser, one past its expiry, one revoked, or one never
  # issued here.
  defp refused_way(:used, %{dir: dir}, code, peer) do
    other = DirectoryServer.account!(dir.dir, dir.url)
    head = DirectoryServer.cached!(other)
    {:ok, hash} = Sanctum.Invitations.code_hash(code)

    {:ok, _admitted} =
      Sanctum.Newcomer.admit(
        Arca.Test.SuiteBoot.instance(),
        {:invitation, hash},
        %{identifier: other.identifier, directory_url: dir.url, head_hash: head.head_hash},
        []
      )

    {code, tunneled(peer)}
  end

  defp refused_way(:expired, %{invitation: invitation}, code, peer) do
    past = DateTime.add(DateTime.utc_now(), -1, :second)

    {1, _rows} =
      Arca.Repo.update_all(
        from(i in Arca.Schemas.Invitation, where: i.id == ^invitation.id),
        set: [expires_at: past]
      )

    {code, tunneled(peer)}
  end

  defp refused_way(:revoked, %{invitation: invitation}, code, peer) do
    {1, _rows} =
      Arca.Repo.update_all(
        from(i in Arca.Schemas.Invitation, where: i.id == ^invitation.id),
        set: [revoked_at: DateTime.utc_now()]
      )

    {code, tunneled(peer)}
  end

  defp refused_way(:unknown, _context, _code, peer),
    do: {Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false), tunneled(peer)}

  # A sign-in at the CYFR's page through the tunnel peer `peer`, under
  # `admission`, answered by the account's passkey: what
  # `Sanctum.SignIn.answer/3` answers.
  defp page_sign_in(account, admission, peer, entry \\ :tunnel) do
    binding = {:browser, "channel-#{System.unique_integer([:positive])}"}

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(Arca.Test.SuiteBoot.instance(), :sign_in, binding,
        admission: admission,
        entry: entry
      )

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))

    Sanctum.SignIn.answer(Arca.Test.SuiteBoot.instance(), answer, binding,
      entry: entry,
      peer: peer
    )
  end

  # The account's person held here, and the invitation's installation as
  # the refusal `reason` of its redemption finds it: listed in another's
  # space, removed from it, or the person holding no space here.
  defp refused_install!(:not_standing, %{account: account, dir: dir}) do
    head = DirectoryServer.cached!(account)

    {:ok, _person} =
      Sanctum.Test.People.remote(
        %{id: "github|https://github.com|channel-#{System.unique_integer([:positive])}"},
        %{identifier: account.identifier, directory_url: dir.url, head_hash: head.head_hash}
      )
  end

  defp refused_install!(reason, %{first: first, tunnel_key: tunnel_key} = context) do
    _user = held!(context)

    actor =
      Prima.Actor.in_athanor(
        Arca.Test.SuiteBoot.instance(),
        Sanctum.Test.People.athanor!(first.id).id
      )

    {:ok, row} =
      Arca.PairedClients.record_install(actor, %{user_id: first.id, tunnel_key: tunnel_key})

    if reason == :install_removed,
      do: {:ok, %{standing: "removed"}} = Arca.PairedClients.remove(actor, row.id)
  end

  # The account's person, held here before its hello: let in by an open
  # door with the account's device, which is paired.
  defp held!(%{account: account, key: key, first: first}) do
    {:ok, _allow} =
      Sanctum.Door.Store.allow(Arca.Test.SuiteBoot.instance(), "wildcard", "*", first.id)

    Sanctum.Test.Devices.admitted!(account, key).user
  end

  defp invitations, do: Arca.Repo.all(from(i in Arca.Schemas.Invitation, order_by: i.id))

  defp installs,
    do: Arca.Repo.all(from(c in Arca.Schemas.PairedClient, where: c.source_kind == "install"))

  defp device_clients,
    do: Arca.Repo.all(from(c in Arca.Schemas.PairedClient, where: c.source_kind == "device_cert"))

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  # A device of a person here, paired and not yet connected on any
  # channel of the test's.
  defp glass, do: pair!(seated(%{}).session_ctx)

  # `device` as another key would present it: its client and certificate,
  # and a private key its client's row does not store.
  defp stranger(device) do
    {_pub, private} = :crypto.generate_key(:eddsa, :ed25519)
    %{device | private: private}
  end

  # A person in their own athanor, and the context their session
  # establishes there.
  defp seated(_context) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|channel-#{n}",
        provider: "github",
        email: "channel#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(user)

    built =
      Context.build(
        instance: Arca.Test.SuiteBoot.instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        athanor_id: athanor.id,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(built)

    {:ok, session_ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), session.token,
        focus: athanor.id,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    %{user: user, athanor: athanor, session_ctx: session_ctx}
  end

  # A device of the person `session_ctx` names, paired here as a hello
  # pairs one, from its own address: its client, certificate and keys.
  defp pair!(session_ctx) do
    source = "198.51.100.#{rem(System.unique_integer([:positive]), 250) + 1}"
    paired = Sanctum.Test.Devices.paired!(session_ctx.user_id, source)
    {pub, private} = paired.key
    %{cert: paired.certificate, client_id: paired.client_id, pub: pub, private: private}
  end

  # A sensitive change of the person asked under their session with no
  # proof, which opens its record: the secret the consent signal answers.
  defp asked!(session_ctx, name \\ "github") do
    assert {:error, {:confirmation_required, %{id: id}}} =
             Sanctum.Gate.call_external("vault", session_ctx, vault_args(name))

    id
  end

  # A paired device's channel after its proof verified.
  defp proven(device) do
    {state, challenge} = connected(device)
    {:push, [_standing], state} = send_frame(state, proof_message(challenge, device))
    state
  end

  # A new connection's renewal exchange, up to its challenge.
  defp renewing(device) do
    message =
      Device.encode({:renew, %{client_id: device.client_id, certificate: device.cert}})

    {:reply, :ok, {:text, json}, state} = send_frame(channel(), message)
    {:ok, {:challenge, %{challenge: challenge}}} = Device.decode(Jason.decode!(json), :home)
    {state, challenge}
  end

  # A bounded wait until `certificate` expired on this home's clock.
  defp past_expiry(certificate, tries \\ 300) do
    cond do
      System.system_time(:millisecond) >= certificate.expires_at ->
        :ok

      tries == 0 ->
        flunk("the certificate did not expire")

      true ->
        # sleep-ok: poll interval of past_expiry's bounded wait (300 tries) for the certificate to
        # expire
        Process.sleep(10)
        past_expiry(certificate, tries - 1)
    end
  end

  defp connect_message(glass),
    do: Device.encode({:connect, %{client_id: glass.client_id, certificate: glass.cert}})

  defp proof_message(challenge, glass),
    do: Device.encode({:proof, %{proof: Proof.sign(challenge, glass.private)}})

  defp intent_message(id, operation, args),
    do: Device.encode({:intent, %{id: id, operation: operation, args: args}})

  # A glass connected and challenged: the channel's state and the challenge
  # it answered.
  defp connected(glass) do
    {:reply, :ok, {:text, json}, state} = send_frame(channel(), connect_message(glass))
    {:ok, {:challenge, %{challenge: challenge}}} = Device.decode(Jason.decode!(json), :home)
    {state, challenge}
  end

  defp relay_to(test) do
    receive do
      message -> send(test, message)
    end

    relay_to(test)
  end

  # Which function read `Sanctum.DeviceCerts.now/0` in this process since
  # the last call, as `{module, function, arity}`, and what each read was
  # answered, in order.
  defp clock_reads(session) do
    delivered = :trace.delivered(session, self())
    assert_receive {:trace_delivered, _test, ^delivered}, 5_000
    clock_reads_now([], [])
  end

  defp clock_reads_now(readers, times) do
    receive do
      {:trace, _test, :call, _now, {_module, _function, _arity} = reader} ->
        clock_reads_now([reader | readers], times)

      {:trace, _test, :return_from, _now, time} ->
        clock_reads_now(readers, [time | times])
    after
      0 -> {Enum.reverse(readers), Enum.reverse(times)}
    end
  end

  defp send_frame(state, message),
    do: DeviceChannel.handle_in({Jason.encode!(message), [opcode: :text]}, state)

  # What the channel answers anything with once it closed.
  defp stopped(state), do: {:stop, {:shutdown, :closed}, state}

  # A refusal: the close code with the class as its reason, exactly one
  # decision for the connection's refusal, and a channel closed for good.
  # A client whose standing ended is told its pairing ended first.
  defp assert_refused(result, code, class \\ "unauthenticated", caller \\ :none) do
    {frames, state} =
      case result do
        {:stop, :normal, {^code, ^class}, state} -> {[], state}
        {:stop, :normal, {^code, ^class}, frames, state} -> {frames, state}
      end

    assert frames == pairing_ended(state, code)
    assert_one_decision(state, class, caller)
    assert_closed(state)
    state
  end

  # A refusal made after the member lost its slot: told as `assert_told/4`
  # tells it, with no decision row, since nothing is written to a file the
  # member no longer holds.
  defp assert_told_unrecorded(result, code, class, sentences) do
    assert {:stop, :normal, {^code, ^class}, [{:text, json}], state} = result

    assert {:ok, {:refused, %{error: %{"class" => ^class, "message" => sentence}}}} =
             Device.decode(Jason.decode!(json), :home)

    assert sentence in List.wrap(sentences)
    assert_closed(state, 0)
    state
  end

  # A hello's or its answer's refusal: `refused` first, its class and the
  # refusal table's sentence (one of `sentences` when a list), then the
  # close in that class, one decision naming the same sentence, and a
  # channel closed for good.
  defp assert_told(result, code, class, sentences) do
    assert {:stop, :normal, {^code, ^class}, [{:text, json}], state} = result

    assert {:ok, {:refused, %{error: %{"class" => ^class, "message" => sentence}}}} =
             Device.decode(Jason.decode!(json), :home)

    assert sentence in List.wrap(sentences)
    decision = assert_one_decision(state, class, :none)
    assert decision.reason == sentence
    assert_closed(state)
    state
  end

  # A refusal that answers an intent first: its frame, then as above.
  defp assert_refused_answering(result, code \\ 4401, class \\ "unauthenticated") do
    assert {:stop, :normal, {^code, ^class}, [{:text, json} | rest], state} = result
    assert rest == pairing_ended(state, code)
    caller = if state.client, do: :established, else: :none
    decision = assert_one_decision(state, class, caller)
    assert_closed(state)
    {Jason.decode!(json), decision}
  end

  # The `revoke` naming no grant that a `4403` sends an established client.
  defp pairing_ended(%{client: %Context{client_id: client_id}}, 4403),
    do: [{:text, Jason.encode!(Device.encode({:revoke, %{client_id: client_id}}))}]

  defp pairing_ended(_state, _code), do: []

  # Closed for good: every timer cancelled, and a frame of any kind, a
  # control frame or a timer the transport still delivers is acted on and
  # recorded never, and stops the connection.
  defp assert_closed(state, recorded \\ 1) do
    assert state.closed == true
    assert is_nil(state.deadline) and is_nil(state.expiry) and is_nil(state.keepalive)

    for {frame, opcode} <- [
          {"{}", :text},
          {"{not json", :text},
          {"{}", :binary},
          {String.duplicate(" ", 131_073), :text}
        ] do
      assert DeviceChannel.handle_in({frame, [opcode: opcode]}, state) == stopped(state)
    end

    assert DeviceChannel.handle_control({"", [opcode: :ping]}, state) == stopped(state)

    for kind <- [:deadline, :expiry, :keepalive] do
      assert DeviceChannel.handle_info({DeviceChannel, kind, make_ref()}, state) ==
               stopped(state)
    end

    refusals = Enum.filter(decisions_of(state.ctx.request_id), &(&1.admission == "refused"))
    assert length(refusals) == recorded
  end

  # One refusal for the connection, counted by its request id, and it is
  # the refused message's, under the call id the channel assigned it:
  # refused, on the external plane, in its class, under no caller before a
  # proof and the client's after, and no call row of the
  # transport's.
  defp assert_one_decision(state, class, caller) do
    request_id = state.ctx.request_id
    call_id = state.call_id
    assert "call_" <> _ = call_id

    assert [decision] =
             Enum.filter(decisions_of(request_id), &(&1.admission == "refused"))

    assert decision.call_id == call_id
    assert decision.plane == "external"
    assert decision.refusal_class == class

    rows = Arca.Repo.all(from(l in Arca.Schemas.CallLog, where: l.id == ^call_id))

    case caller do
      # No caller: no actor, a null tenant, and no call row (the
      # table's tenant columns stay non-null).
      :none ->
        assert is_nil(decision.user_id)
        assert is_nil(decision.athanor_id)
        assert rows == []

      # The client's: its person and athanor, and the one call row
      # the decision writes for a caller, none of the transport's own.
      :established ->
        assert decision.user_id == state.client.user_id
        assert decision.athanor_id == state.client.athanor_id
        assert [%{status: "error"}] = rows
    end

    decision
  end

  defp decisions_of(request_id),
    do: Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.request_id == ^request_id))

  # A frame of exactly `size` bytes: the message's JSON, padded with the
  # whitespace JSON allows after a value.
  defp padded(message, size) do
    json = Jason.encode!(message)
    json <> String.duplicate(" ", size - byte_size(json))
  end

  @doc false
  # A telemetry handler holding the test process's insert of a device
  # certificate past its one-second life, so the channel's check of the
  # replacement finds it expired.
  def hold_certificate_insert(_event, _measurements, %{source: "device_certificates"} = meta, me) do
    if self() == me and String.starts_with?(meta[:query] || "", "INSERT"),
      # sleep-ok: the insert is held past the certificate's one-second life, as the comment above
      # says
      do: Process.sleep(1_100)

    :ok
  end

  def hold_certificate_insert(_event, _measurements, _metadata, _me), do: :ok

  @doc false
  # A telemetry handler that loses this member's slot at the second read
  # of a person's own athanor in the test process: during a returning
  # device's answer the first is the sign-in's fill check
  # (`Sanctum.Provisioning.after_sign_in/1`) and the second the pairing's
  # (`Sanctum.DeviceUnlock.pair/4`), right before its enrollment. It tells
  # the test it fired, so a flow that no longer reads twice fails the case
  # rather than passing it unexercised.
  def lose_slot(_event, _measurements, %{source: "athanors", query: query}, me)
      when is_binary(query) do
    if self() == me and query =~ "owner_user_id" do
      seen = Process.get({__MODULE__, :owner_reads}, 0) + 1
      Process.put({__MODULE__, :owner_reads}, seen)

      if seen == 2 do
        Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :lost)
        send(me, :slot_lost)
      end
    end

    :ok
  end

  def lose_slot(_event, _measurements, _metadata, _me), do: :ok

  # The standing bound a revocation's close is held to (`Sanctum.Caller.fresh?/1`).
  defp two_second_deadline, do: System.monotonic_time(:millisecond) + 2_000

  # Every frame up to and including the close, all before `deadline`.
  defp frames_until_close(socket, deadline, frames) do
    frame = ws_recv(socket, deadline)
    frames = [frame | frames]

    case frame do
      {8, _close} -> Enum.reverse(frames)
      _other -> frames_until_close(socket, deadline, frames)
    end
  end

  # A telemetry handler: on the first stream's admission, the stream's
  # pairing is revoked in the channel's own process, after admission read
  # the pairing and before the grant is delivered.
  @doc false
  def revoke_after_admission(
        _event,
        _measurements,
        %{tool: "stream:prompt.changes"},
        _config
      ) do
    key = {__MODULE__, :revoke_after_admission}

    case Process.delete(key) do
      {ctx, client_id} ->
        answer = Sanctum.TestContext.confirming(ctx, &Sanctum.Pairing.remove(&1, client_id))
        send(self(), {:revoked_after_admission, answer})

      nil ->
        :ok
    end
  end

  def revoke_after_admission(_event, _measurements, _metadata, _config),
    do: :ok

  @doc false
  # Removes the pairing once, from the channel's process, at the refusal
  # of a second action.
  def revoke_on_refusal(_event, _measurements, %{refusal_class: class}, _config)
      when class in [:invalid_argument, "invalid_argument"] do
    case Process.delete({__MODULE__, :revoke_on_refusal}) do
      {ctx, client_id} ->
        answer = Sanctum.TestContext.confirming(ctx, &Sanctum.Pairing.remove(&1, client_id))
        send(self(), {:revoked_on_refusal, answer})

      nil ->
        :ok
    end
  end

  def revoke_on_refusal(_event, _measurements, _metadata, _config), do: :ok

  # The same over a real socket: the revocation runs in the transport's
  # process, once, and tells the test when it committed.
  @doc false
  def revoke_after_socket_admission(
        _event,
        _measurements,
        %{tool: "stream:prompt.changes"},
        {ctx, client_id, owner, marker}
      ) do
    unless Process.get(marker) do
      Process.put(marker, true)
      answer = Sanctum.TestContext.confirming(ctx, &Sanctum.Pairing.remove(&1, client_id))
      send(owner, {:revoked_after_socket_admission, answer, System.monotonic_time(:millisecond)})
    end
  end

  def revoke_after_socket_admission(_event, _measurements, _metadata, _config), do: :ok
end
