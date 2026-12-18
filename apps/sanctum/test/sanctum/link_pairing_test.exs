# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.LinkPairingTest do
  @moduledoc """
  An installation of the CYFR app on the device list (`Sanctum.Pairing`,
  `Sanctum.Link`): a person approves one whole request, pasted or reached
  by its typed code, under a fresh confirmation; removing an installation
  ends what came through it and nothing that came through another;
  retiring an account key ends what it signed through every installation
  and leaves the installations listed; and what a device is issued or
  unlocks through the tunnel is the installation's it came through.

  A device comes here by its hello (`Sanctum.Test.Devices`, against a
  scripted directory); every change is confirmed by the person's first
  device over its channel, so the person keeps the account their devices
  are keys of.
  """

  # The directory seam, the setup token, the directory setting, the
  # exposure and the link's pending requests are process-wide.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{DeviceCertificate, DirectoryHead, PairedClient, Session, User}
  alias Prima.DeviceCert.Proof
  alias Sanctum.{Context, DeviceCerts, DeviceUnlock, Link, Pairing}
  alias Sanctum.Test.{DirectoryServer, Devices}

  @token String.duplicate("6b", 32)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup %{tls: tls} = tags do
    Arca.Test.Sandbox.setup!(tags)
    Arca.Cache.init()
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    on_exit(fn -> Link.changed_all(instance()) end)
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)
    Sanctum.TestContext.change_values!(&%{&1 | exposure: :public})
    Sanctum.TestContext.setup_token!(@token)
    Arca.Repo.delete_all(User)
    Link.changed_all(instance())

    account = DirectoryServer.account!(dir.dir, dir.url)
    device = Devices.admitted!(account, List.last(account.devices), {:setup, @token})
    %{dir: dir, account: account, device: device, session_ctx: session_ctx!(device)}
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # The device's person's own browser session on the loopback listener,
  # focused on their athanor.
  defp session_ctx!(%{user: user, certificate: certificate}) do
    built =
      Context.build(
        instance: instance(),
        user_id: user.id,
        provider: "passkey",
        athanor_id: certificate.athanor,
        permissions: [:*],
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} =
      Sanctum.TestContext.create_session(built, Sanctum.address(instance(), :loopback))

    {:ok, session_ctx} =
      Sanctum.Caller.establish(instance(), session.token,
        focus: certificate.athanor,
        refresh: false,
        entry: :loopback,
        via: :screen
      )

    session_ctx
  end

  # A change the person asks under their session, confirmed by `by`, a
  # device of their account here, over its channel; then made again
  # naming the record.
  defp device_confirmed!(session_ctx, by, change),
    do: change.(device_proven!(session_ctx, by, change))

  # The session's context naming the record `change` opened, confirmed by
  # the device `by`, the change not yet made again. The same change asked
  # again while a record of it already stands confirmed (its earlier
  # repeat refused) is handed that record, which needs no second proof.
  defp device_proven!(session_ctx, by, change) do
    {:error, {:confirmation_required, %{id: id}}} = change.(session_ctx)
    ref = Prima.Confirmation.ref(id)

    case Arca.PendingConfirmations.get(Context.actor(session_ctx), ref) do
      {:ok, %{state: "confirmed"}} -> %{session_ctx | confirmation_id: id}
      {:ok, %{state: "pending"}} -> device_signed!(session_ctx, by, id)
    end
  end

  defp device_signed!(session_ctx, by, id) do
    ref = Prima.Confirmation.ref(id)
    device_ctx = Devices.connected!(by)
    {:ok, binding, opts} = Sanctum.SignIn.binding(device_ctx)

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(instance(), :confirm, binding, [ctx: device_ctx, ref: ref] ++ opts)

    {:ok, %{purpose: :confirm, ref: ^ref}} =
      Sanctum.SignIn.answer(instance(), Devices.answer(request, by.key), binding,
        ref: ref,
        entry: :loopback
      )

    %{session_ctx | confirmation_id: id}
  end

  # An installation of the person on the device list, as an approval
  # writes it: its row and its peer, the key in hex.
  defp install!(session_ctx) do
    {:ok, row} =
      Arca.PairedClients.record_install(Context.actor(session_ctx), %{
        user_id: session_ctx.user_id,
        tunnel_key: key()
      })

    :ok = Link.changed(instance(), [row.source_id])
    Map.put(row, :peer, row.source_id)
  end

  # The person's install rows, oldest first: the key each holds, in bytes
  # and as its source id, and its standing.
  defp installs(user_id) do
    from(c in PairedClient,
      where: c.user_id == ^user_id and c.source_kind == "install",
      order_by: [asc: c.inserted_at, asc: c.id],
      select: {c.tunnel_key, c.source_id, c.standing}
    )
    |> Arca.Repo.all()
  end

  # The certificates of the paired client `client_id`: the installation
  # each was issued through and its state, sorted.
  defp certificates(client_id) do
    from(c in DeviceCertificate,
      where: c.paired_client_id == ^client_id,
      select: {c.via, c.state}
    )
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  defp client_standing(client_id), do: Arca.Repo.get!(PairedClient, client_id).standing

  # The installations the person's sessions came through, sorted, the
  # ones made off the tunnel left out.
  defp session_vias(user_id) do
    from(s in Session, where: s.user_id == ^user_id and not is_nil(s.via), select: s.via)
    |> Arca.Repo.all()
    |> Enum.sort()
  end

  # The pending requests of `peers` given the code `code`, among the ones
  # the link keeps for this opening.
  defp coded!(peers, code) do
    %Prima.Instance{id: id} = instance()

    :sys.replace_state(Link, fn state ->
      update_in(state.pending[id], fn {activation, pending} ->
        {activation,
         Map.new(pending, fn
           {peer, {at, order, held}} ->
             {peer, {at, order, if(peer in peers, do: code, else: held)}}
         end)}
      end)
    end)

    :ok
  end

  # A socket the tunnel peer `peer` opened, tracked by the link, and a
  # monitor on it.
  defp socket!(peer) do
    test = self()

    pid =
      spawn(fn ->
        :ok = Link.track(instance(), peer, self())
        send(test, {:tracked, self()})
        receive do: (:never -> :ok)
      end)

    on_exit(fn -> Process.exit(pid, :kill) end)
    assert_receive {:tracked, ^pid}
    {pid, Process.monitor(pid)}
  end

  # The person signed in with the account's passkey through the
  # installation `peer`: the session's token.
  defp signed_in!(account, peer) do
    binding = {:browser, "csrf-" <> peer}

    {:ok, %{request: request}} =
      Sanctum.SignIn.request(instance(), :sign_in, binding, entry: :tunnel)

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))

    {:ok, %{purpose: :sign_in, session_token: token}} =
      Sanctum.SignIn.answer(instance(), answer, binding, entry: :tunnel, peer: peer)

    token
  end

  # The device key `device` of `account` admitted by its hello through the
  # installation `peer`.
  defp through!(account, device, peer),
    do: Devices.admitted!(account, device, nil, Devices.holder(), :tunnel, peer)

  # The device's channel context through the installation `peer`, as the
  # channel carries its peer to the client.
  defp tunnel_ctx!(admitted, peer),
    do: %{Devices.connected!(admitted, "198.51.100.41", :tunnel) | peer: peer}

  defp unlocked!(ctx, {_public, private}) do
    {:ok, %{challenge: challenge}} = DeviceUnlock.unlock(ctx, %{})

    {:ok, answer} =
      DeviceUnlock.unlock(ctx, %{"proof" => Proof.encode(Proof.sign(challenge, private))})

    answer
  end

  defp aged!(identifier) do
    {1, _} =
      Arca.Repo.update_all(from(h in DirectoryHead, where: h.identifier == ^identifier),
        set: [verified_at: DateTime.add(Arca.ServerMetaStorage.now!(), -3_600, :second)]
      )

    :ok
  end

  # ---------------------------------------------------------------------------
  # Approval
  # ---------------------------------------------------------------------------

  describe "approving a pasted request" do
    test "writes an install row with exactly that key, through its confirmation, and the " <>
           "key then stands",
         %{device: device, session_ctx: session_ctx} do
      key = key()
      peer = hex(key)
      code = Link.code(peer).code
      request = Link.request(peer)

      assert {:error, {:confirmation_required, %{id: id}}} =
               Pairing.approve(session_ctx, request)

      # Asked, nothing is written: the key does not stand yet.
      assert installs(device.user.id) == []
      assert Link.reach(instance(), peer) == :refused

      # The record shows the installation's code, which the person compares.
      {:ok, record} =
        Arca.PendingConfirmations.get(Context.actor(session_ctx), Prima.Confirmation.ref(id))

      {:ok, home} =
        Prima.Identity.Encoding.canonical_home(Sanctum.private_address(instance()))

      {:ok, athanor} = Sanctum.Tenancy.Athanors.get(instance(), session_ctx.athanor_id)

      assert Jason.decode!(record.preview) == %{
               "home" => home,
               "athanor" => athanor.name,
               "operation" => "pairing.approve",
               "resource" => "CYFR app " <> code
             }

      assert {:ok, row} =
               device_confirmed!(session_ctx, device, &Pairing.approve(&1, "  #{request}\n"))

      assert {row.source_kind, row.source_id, row.standing} == {"install", peer, "active"}
      assert installs(device.user.id) == [{key, peer, "active"}]
      assert Link.reach(instance(), peer) == {:standing, row.id}
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), as the tool answers it.
  describe "what the tool answers an installation" do
    test "a resolve, an approval and the installations are their declared entries", %{
      device: device,
      session_ctx: session_ctx
    } do
      held = &Prima.Test.Answers.assert_answer(Sanctum.Provider, "pairing", &1, &2, &3)
      call = &Sanctum.Providers.Pairing.handle(&1, &2)
      typed = hex(key())
      refute Link.admit(instance(), typed)

      %{request: request} =
        held.(
          "resolve",
          "request",
          call.(session_ctx, %{"action" => "resolve", "code" => Link.code(typed).code})
        )

      assert %{standing: "active"} =
               held.(
                 "approve",
                 "standing",
                 device_confirmed!(
                   session_ctx,
                   device,
                   &call.(&1, %{"action" => "approve", "request" => request})
                 )
               )

      assert %{installs: [_]} =
               held.(
                 "installs",
                 "installs",
                 call.(%{session_ctx | platform_admin: true}, %{"action" => "installs"})
               )
    end
  end

  describe "approving by a typed code" do
    test "with one pending match approves that key and no other", %{
      device: device,
      session_ctx: session_ctx
    } do
      [typed, other] = [hex(key()), hex(key())]
      refute Link.admit(instance(), typed)
      refute Link.admit(instance(), other)

      assert {:ok, %{request: request, check: check}} =
               Pairing.resolve(session_ctx, Link.code(typed).code)

      assert request == Link.request(typed)
      assert check == Link.code(typed).check

      assert {:ok, row} = device_confirmed!(session_ctx, device, &Pairing.approve(&1, request))
      assert row.source_id == typed

      assert installs(device.user.id) == [{Base.decode16!(typed, case: :lower), typed, "active"}]
      assert Link.reach(instance(), typed) == {:standing, row.id}
      assert Link.reach(instance(), other) == :refused
      refute Link.admit(instance(), other)
    end

    test "with no pending match approves nothing", %{device: device, session_ctx: session_ctx} do
      never_asked = hex(key())

      assert Pairing.resolve(session_ctx, Link.code(never_asked).code) ==
               {:error, :install_code_unknown}

      assert Pairing.resolve(session_ctx, "not a code") == {:error, :install_code_unknown}
      assert installs(device.user.id) == []
    end

    test "confirming writes the key the code named when it was resolved, after the pending " <>
           "list changed so that the code names another",
         %{device: device, session_ctx: session_ctx} do
      [first, later, dropped] = [hex(key()), hex(key()), hex(key())]
      code = Link.code(first).code
      refute Link.admit(instance(), first)

      {:ok, %{request: request}} = Pairing.resolve(session_ctx, code)
      proven = device_proven!(session_ctx, device, &Pairing.approve(&1, request))

      # The first key's pending entry goes, dropped with another that
      # shares its code, and a later key now holds the code. No two keys'
      # digests share a code in practice: the kept requests are given it,
      # as the server keeps a request's code.
      refute Link.admit(instance(), dropped)
      coded!([dropped], code)

      assert Link.resolve(instance(), code) == {:error, :ambiguous}
      assert Link.resolve(instance(), code) == {:error, :no_match}

      refute Link.admit(instance(), later)
      coded!([later], code)
      assert Link.resolve(instance(), code) == {:ok, later}

      # The confirmation names the first key's whole request: the later
      # key's is asked afresh, and nothing is written for it.
      assert {:error, {:confirmation_required, _record}} =
               Pairing.approve(proven, Link.request(later))

      assert installs(device.user.id) == []

      assert {:ok, row} = Pairing.approve(proven, request)
      assert row.source_id == first
      assert installs(device.user.id) == [{Base.decode16!(first, case: :lower), first, "active"}]
      assert Link.reach(instance(), first) == {:standing, row.id}
      assert Link.reach(instance(), later) == :refused
    end
  end

  describe "approval refusals" do
    test "text that is no request is refused before anything is asked", %{
      device: device,
      session_ctx: session_ctx
    } do
      peer = hex(key())

      for text <- [
            "",
            "not a request",
            "cyfr-join/1/abc",
            "cyfr-join/2/" <> peer,
            "cyfr-join/1/" <> String.upcase(peer)
          ] do
        assert Pairing.approve(session_ctx, text) == {:error, :install_request_invalid}, text
      end

      assert Arca.Repo.all(
               from(c in "pending_confirmations",
                 where: c.user_id == ^session_ctx.user_id and c.state == "pending",
                 select: c.operation
               )
             ) == []

      assert installs(device.user.id) == []
    end

    test "a key already listed is refused listed", %{device: device, session_ctx: session_ctx} do
      key = key()
      peer = hex(key)
      approve = &Pairing.approve(&1, Link.request(peer))

      {:ok, row} = device_confirmed!(session_ctx, device, approve)
      assert device_confirmed!(session_ctx, device, approve) == {:error, :install_listed}
      assert installs(device.user.id) == [{key, peer, "active"}]
      assert Link.reach(instance(), peer) == {:standing, row.id}
    end

    test "a removed key is refused removed until it is allowed again, and is then approved " <>
           "anew",
         %{device: device, session_ctx: session_ctx} do
      key = key()
      peer = hex(key)
      approve = &Pairing.approve(&1, Link.request(peer))
      {:ok, row} = device_confirmed!(session_ctx, device, approve)

      {:ok, %{standing: "removed"}} =
        device_confirmed!(session_ctx, device, &Pairing.remove(&1, row.id))

      assert device_confirmed!(session_ctx, device, approve) == {:error, :install_removed}
      assert installs(device.user.id) == [{key, peer, "removed"}]
      assert Link.reach(instance(), peer) == :refused

      {:ok, %{standing: "revoked"}} =
        device_confirmed!(session_ctx, device, &Pairing.allow_again(&1, row.id))

      assert {:ok, again} = device_confirmed!(session_ctx, device, approve)
      assert again.id != row.id
      assert installs(device.user.id) == [{key, peer, "revoked"}, {key, peer, "active"}]
      assert Link.reach(instance(), peer) == {:standing, again.id}
    end
  end

  # ---------------------------------------------------------------------------
  # Removal
  # ---------------------------------------------------------------------------

  describe "removing an installation" do
    # Two installations that sync one passkey share its row and hold a
    # session each, told apart by the installation they came through.
    test "one passkey: ends that installation's session, sockets and link, and leaves the " <>
           "other's signed in",
         %{account: account, dir: dir, device: device, session_ctx: session_ctx} do
      account = DirectoryServer.add_passkey!(dir.dir, account)
      [a, b] = [install!(session_ctx), install!(session_ctx)]
      token_a = signed_in!(account, a.peer)
      token_b = signed_in!(account, b.peer)

      assert session_vias(device.user.id) == Enum.sort([a.id, b.id])

      assert [_one_passkey] =
               Arca.Repo.all(
                 from(c in PairedClient,
                   where: c.user_id == ^device.user.id and c.source_kind == "passkey"
                 )
               )

      {socket_a, ref_a} = socket!(a.peer)
      {socket_b, _ref_b} = socket!(b.peer)

      {:ok, _owner} =
        Registry.register(
          Sanctum.Link.Channels,
          {:control, Arca.Test.SuiteBoot.instance().id},
          nil
        )

      assert {:ok, %{standing: "removed"}} =
               device_confirmed!(session_ctx, device, &Pairing.remove(&1, a.id))

      assert_receive {:DOWN, ^ref_a, :process, ^socket_a, :killed}
      a_peer = a.peer
      assert_receive {:link_drop, ^a_peer}
      b_peer = b.peer
      refute_received {:link_drop, ^b_peer}
      assert Process.alive?(socket_b)

      assert session_vias(device.user.id) == [b.id]
      assert Sanctum.Session.load(instance(), token_a, :screen) == {:error, :invalid_session}

      assert {:ok, %{user_id: user_id, session_via: via}} =
               Sanctum.Caller.establish(instance(), token_b,
                 focus: session_ctx.athanor_id,
                 refresh: false,
                 entry: :tunnel,
                 peer: b.peer,
                 via: :screen
               )

      assert {user_id, via} == {device.user.id, b.id}
      assert Link.reach(instance(), a.peer) == :refused
      assert Link.reach(instance(), b.peer) == {:standing, b.id}
    end

    # A device key used through two installations has a certificate from
    # each, on one device row.
    test "one device key: ends what came through that installation, and the device row goes " <>
           "with the last one",
         %{account: account, dir: dir, device: device, session_ctx: session_ctx} do
      account = DirectoryServer.add_device!(dir.dir, account)
      key = List.last(account.devices)
      [a, b] = [install!(session_ctx), install!(session_ctx)]

      via_a = through!(account, key, a.peer)
      via_b = through!(account, key, b.peer)
      assert via_a.client_id == via_b.client_id
      client_id = via_a.client_id
      assert certificates(client_id) == Enum.sort([{a.id, "active"}, {b.id, "active"}])

      ctx_a = tunnel_ctx!(via_a, a.peer)
      ctx_b = tunnel_ctx!(via_b, b.peer)
      %{ticket: ticket_a, session_id: session_a} = unlocked!(ctx_a, key)
      {:ok, _a} = DeviceUnlock.redeem(instance(), ticket_a, :tunnel, a.peer)
      %{ticket: ticket_b, session_id: session_b} = unlocked!(ctx_b, key)
      {:ok, _b} = DeviceUnlock.redeem(instance(), ticket_b, :tunnel, b.peer)
      assert session_vias(device.user.id) == Enum.sort([a.id, b.id])

      assert {:ok, %{standing: "removed"}} =
               device_confirmed!(session_ctx, device, &Pairing.remove(&1, a.id))

      assert certificates(client_id) == Enum.sort([{a.id, "revoked"}, {b.id, "active"}])
      assert Arca.Repo.get(Session, session_a) == nil
      assert %{via: via} = Arca.Repo.get(Session, session_b)
      assert via == b.id
      assert client_standing(client_id) == "active"
      assert {:error, :revoked} = DeviceCerts.verify_request(via_a.certificate, ctx_a)
      assert {:ok, _ctx} = DeviceCerts.verify_request(via_b.certificate, ctx_b)

      assert {:ok, %{standing: "removed"}} =
               device_confirmed!(session_ctx, device, &Pairing.remove(&1, b.id))

      assert certificates(client_id) == Enum.sort([{a.id, "revoked"}, {b.id, "revoked"}])
      assert Arca.Repo.get(Session, session_b) == nil
      assert client_standing(client_id) == "removed"

      # The person's other device, certified at the loopback entry, stands.
      assert client_standing(device.client_id) == "active"
    end
  end

  describe "retiring an account key" do
    test "ends that key's certificates and sessions through every installation and leaves " <>
           "the installations listed",
         %{account: account, dir: dir, device: device, session_ctx: session_ctx} do
      account = DirectoryServer.add_passkey!(dir.dir, account)
      account = DirectoryServer.add_device!(dir.dir, account)
      key = List.last(account.devices)
      [a, b] = [install!(session_ctx), install!(session_ctx)]

      %{client_id: client_id} = through!(account, key, a.peer)
      %{client_id: ^client_id} = through!(account, key, b.peer)
      _token_a = signed_in!(account, a.peer)
      _token_b = signed_in!(account, b.peer)
      assert session_vias(device.user.id) == Enum.sort([a.id, b.id])

      # The account retires the device key and the passkey; this CYFR's
      # next refresh walks them out.
      passkey = hd(account.passkeys)
      account = DirectoryServer.remove_key!(dir.dir, account, DirectoryServer.kid(key))

      account =
        DirectoryServer.remove_key!(dir.dir, account, Prima.Identity.Key.kid(passkey.pub))

      aged!(account.identifier)

      assert {:ok, %{head_hash: head}} =
               Sanctum.IdentityFreshness.fresh?(instance(), account.identifier)

      assert head == DirectoryServer.head(account)

      assert certificates(client_id) == Enum.sort([{a.id, "revoked"}, {b.id, "revoked"}])
      assert client_standing(client_id) == "revoked"
      assert session_vias(device.user.id) == []

      assert installs(device.user.id) == [
               {Base.decode16!(a.peer, case: :lower), a.peer, "active"},
               {Base.decode16!(b.peer, case: :lower), b.peer, "active"}
             ]

      assert Link.reach(instance(), a.peer) == {:standing, a.id}
      assert Link.reach(instance(), b.peer) == {:standing, b.id}

      # The account's key that stays, the first device's, is untouched.
      assert client_standing(device.client_id) == "active"
    end
  end

  # ---------------------------------------------------------------------------
  # Issued and unlocked through an installation
  # ---------------------------------------------------------------------------

  describe "a certificate through the tunnel" do
    test "is refused not_standing through an installation removed meanwhile, or through none",
         %{account: account, dir: dir, device: device, session_ctx: session_ctx} do
      [a, b] = [install!(session_ctx), install!(session_ctx)]

      {:ok, %{standing: "removed"}} =
        device_confirmed!(session_ctx, device, &Pairing.remove(&1, a.id))

      {:ok, rows} =
        Arca.PairedClients.list(Context.actor(session_ctx),
          user_id: device.user.id,
          standing: :active
        )

      client = Enum.find(rows, &(&1.id == device.client_id))

      {:ok, %{head_hash: head}} =
        Arca.PersonIdentities.get(Prima.Actor.system(instance()), device.user.id)

      before = certificates(client.id)

      assert DeviceCerts.issue(instance(), client, head, :tunnel, a.id) == {:error, :not_standing}

      assert DeviceCerts.issue(instance(), client, head, :tunnel, :none) ==
               {:error, :not_standing}

      assert certificates(client.id) == before

      # Through a standing installation it is issued, and records it.
      assert {:ok, _certificate} = DeviceCerts.issue(instance(), client, head, :tunnel, b.id)
      assert certificates(client.id) == Enum.sort([{b.id, "active"} | before])

      # A hello of another key of the account, through a peer on no
      # install row, pairs nothing: a person here without a code is let in
      # under Devices.
      account = DirectoryServer.add_device!(dir.dir, account)
      {pub, _priv} = other = List.last(account.devices)
      {client_id, request} = Devices.hello!(account, other, nil, Devices.holder(), :tunnel)

      answer = Devices.answer(request, other)

      assert DeviceUnlock.admit(instance(), client_id, answer, :tunnel, hex(key())) ==
               {:error, :link_refused}

      assert Arca.Repo.all(from(c in PairedClient, where: c.device_public_key == ^pub)) == []
    end
  end

  describe "the unlock through an installation" do
    test "is redeemed only through that installation, for a session made through it", %{
      account: account,
      dir: dir,
      device: device,
      session_ctx: session_ctx
    } do
      account = DirectoryServer.add_device!(dir.dir, account)
      key = List.last(account.devices)
      [a, b] = [install!(session_ctx), install!(session_ctx)]
      through_a = through!(account, key, a.peer)
      ctx = tunnel_ctx!(through_a, a.peer)

      # Redeemed through another installation, the ticket is refused and spent.
      %{ticket: ticket} = unlocked!(ctx, key)
      assert DeviceUnlock.redeem(instance(), ticket, :tunnel, b.peer) == {:error, :invalid_ticket}
      assert DeviceUnlock.redeem(instance(), ticket, :tunnel, a.peer) == {:error, :invalid_ticket}

      %{ticket: ticket, session_id: session_id} = unlocked!(ctx, key)
      assert {:ok, %{token: token}} = DeviceUnlock.redeem(instance(), ticket, :tunnel, a.peer)
      assert %{via: via, client_id: client_id} = Arca.Repo.get(Session, session_id)
      assert {via, client_id} == {a.id, through_a.client_id}
      assert Sanctum.Session.token_hash(token) == Arca.Repo.get(Session, session_id).token_hash
      refute b.id in session_vias(device.user.id)
    end
  end
end
