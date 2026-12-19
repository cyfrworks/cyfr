# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.LinkRosterChangesTest do
  @moduledoc """
  What changes who reaches this server through its link (`Sanctum.Link`),
  each read through the memo a running server keeps, so a change that
  does not drop it fails here. Setting up the first person through the
  tunnel lists that installation in their athanor, and it stands on that
  row; setting up on loopback ends a provisional peer's socket at the
  commit, with no control channel open. A declared restore empties the
  roster: an install key reads joining by the row it suspended, its way
  back, a key that was joining by an invitation the restore revoked
  refuses, and their sockets end.

  One invitation is answered as this CYFR's link and, beside it, its
  browser address, with one code; with no link it is the browser
  address's; while the link is on and not connected and there is no
  browser address none is made. While an invitation is open, or the
  switch (`*`) is on, a key on no install row is joining, and kept as a
  pending request; with neither it is refused. Its redemption through a
  joining key, by a newcomer or by a person already here, lists that
  installation in the redeemer's athanor and spends the code; a browser
  spends the same code and installs nothing; of two who redeem one code
  one gets in and the other reads that it can no longer be used. A
  sign-in through a joining key with no code is a newcomer's only while
  the switch is on, which lists the installation; otherwise a stranger
  reads that they are not invited, and a person already here is let in
  under Devices.

  Every transition that ends a standing (a denial, an allow) ends what
  the key holds open, tells the link service to drop it and refuses it at
  once; every one that ends joining (the code spent, revoked or expired,
  its issuer's standing lost, its thread closed, the switch turned off)
  does the same to the keys joining by it alone, and to nobody else.
  """

  # The setup token, the directory seam, the memo's bound, the link's
  # memo and its registries are process-wide.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{Invitation, PairedClient, Session, User}
  alias Sanctum.{Link, SignIn}
  alias Sanctum.Test.{DirectoryServer, People}

  @token String.duplicate("5e", 32)
  @link "cyfr://link/1/4000/link-roster-changes-test"

  setup_all do
    %{tls: DirectoryServer.tls()}
  end

  setup %{tls: tls} = tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    dir = DirectoryServer.start!(tls)
    Cyfr.Test.SanctumValues.setup_token!(@token)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

    # A reach is memoized for as long as a running server keeps it, so
    # only a change that drops the memo is seen before the bound runs out.
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
    on_exit(fn -> Link.changed_all(instance()) end)
    Link.changed_all(instance())

    # No key is joining from another test: the places one fills stay two
    # minutes, and a test here admits a joining key of its own.
    id = instance().id
    unjoined = fn -> :sys.replace_state(Link, &%{&1 | joining: Map.delete(&1.joining, id)}) end
    on_exit(unjoined)
    unjoined.()

    # The installation holds no person inside this test's transaction.
    Arca.Repo.delete_all(User)
    %{dir: dir}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # A socket the tunnel listener opened for `peer`, tracked before this
  # answers.
  defp tracked!(peer) do
    test = self()

    socket =
      spawn(fn ->
        :ok = Link.track(instance(), peer, self())
        send(test, {:tracked, self()})
        receive do: (:never -> :ok)
      end)

    assert_receive {:tracked, ^socket}
    {socket, Process.monitor(socket)}
  end

  # The link the link service sent when its channel opened, held by this
  # test's process as the open channel, so it ends with the test.
  defp link!(text), do: :ok = Link.channel_open(instance(), text)

  defp installs,
    do: Arca.Repo.all(from(p in PairedClient, where: p.source_kind == "install"))

  defp athanor_of(user_id), do: People.athanor!(user_id).id

  defp account!(dir) do
    account = DirectoryServer.account!(dir.dir, dir.url)
    head = DirectoryServer.cached!(account)
    %{identifier: account.identifier, directory_url: dir.url, head_hash: head.head_hash}
  end

  # The first person, set up by a sign-in answered at `entry`, through
  # `peer` when it is the tunnel's.
  defp set_up!(dir, entry, opts \\ []) do
    account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
    binding = {:browser, "link-roster-#{System.unique_integer([:positive])}"}

    {:ok, %{request: request}} =
      SignIn.request(instance(), :sign_in, binding, admission: {:setup, @token}, entry: entry)

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))

    assert {:ok, %{user: user, session_token: _token}} =
             SignIn.answer(instance(), answer, binding, Keyword.put(opts, :entry, entry))

    user
  end

  # The administrator's context in their own athanor, as the console
  # holds it.
  defp admin(user_id) do
    Sanctum.Context.build(
      instance: instance(),
      user_id: user_id,
      athanor_id: athanor_of(user_id),
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      platform_admin: true,
      via: :screen
    )
  end

  defp create(ctx, args),
    do: Sanctum.Gate.call_external("invitation", ctx, Map.put(args, "action", "create"))

  # An invitation made by `ctx`, naming the thread `thread_id` or none,
  # with the link connected so it can be made.
  defp invite!(ctx, thread_id \\ nil) do
    link!(@link)

    {:ok, %{invitation: invitation, code: code}} =
      Sanctum.Invitations.create(ctx, thread_id, nil)

    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    %{invitation: invitation, hash: hash, code: code}
  end

  # A person besides the first, with their athanor.
  defp person! do
    {:ok, person} =
      People.linked(%{
        id: "github|https://github.com|link-roster-#{System.unique_integer([:positive])}",
        provider: "github"
      })

    person
  end

  # An installation of the person `user_id`, whom the door admits, as every
  # person an admission makes is: an installation stands only while the
  # door admits its person.
  defp installed!(user_id, key) do
    {:ok, row} =
      Arca.PairedClients.record_install(Arca.Test.Actor.in_athanor(athanor_of(user_id)), %{
        user_id: user_id,
        tunnel_key: key
      })

    row
  end

  defp user!(user_id) do
    {:ok, user} = Sanctum.Tenancy.Users.get(instance(), user_id)
    user
  end

  # A key that stood, memoized as standing, with a socket open and the
  # test as the link service's open channel: what a transition that ends
  # its standing must end.
  defp connected!(peer, standing) do
    link!(@link)
    assert Link.reach(instance(), peer) == standing
    tracked!(peer)
  end

  defp ended!(peer, {socket, ref}) do
    assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
    assert_receive {:link_drop, ^peer}
    assert Link.reach(instance(), peer) == :refused
  end

  # A key joining, with a socket open and the test as the link service's
  # open channel, and beside it a key that stands, with a socket of its
  # own: a transition that ends joining ends the first and never the
  # second.
  defp joining_beside_standing!(first) do
    joining = hex(key())
    socket = connected!(joining, :joining)
    standing_key = key()
    row = installed!(first.id, standing_key)
    standing = connected!(hex(standing_key), {:standing, row.id})
    %{joining: joining, socket: socket, standing: {hex(standing_key), standing}}
  end

  defp nobody_else!({peer, {socket, ref}}) do
    refute_received {:DOWN, ^ref, :process, ^socket, _reason}
    refute_received {:link_drop, ^peer}
    assert Process.alive?(socket)
    assert {:standing, _row} = Link.reach(instance(), peer)
  end

  # A sign-in answered at `entry`, through `peer` when it is the
  # tunnel's, under `admission`, by a new account: what SignIn.answer/4
  # answers.
  # The tables of the queries the telemetry handler told of, since the
  # last read.
  defp queries do
    receive do
      {:query, source} -> [source | queries()]
    after
      0 -> []
    end
  end

  defp answered(dir, admission, entry, opts) do
    account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
    answered_as(dir, account, admission, entry, opts)
  end

  # The account that signed, as a named invitation's check reads it.
  defp signer(account, dir), do: %{identifier: account.identifier, directory_url: dir.url}

  # The same, by `account`, a passkey of which signs.
  defp answered_as(_dir, account, admission, entry, opts) do
    binding = {:browser, "link-roster-#{System.unique_integer([:positive])}"}

    {:ok, %{request: request}} =
      SignIn.request(instance(), :sign_in, binding, admission: admission, entry: entry)

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))
    SignIn.answer(instance(), answer, binding, Keyword.put(opts, :entry, entry))
  end

  describe "setup" do
    test "through the tunnel lists the peer's installation in the first person's athanor, " <>
           "and the peer then stands on that row",
         %{dir: dir} do
      key = key()
      peer = hex(key)
      assert Link.reach(instance(), peer) == :provisional

      user = set_up!(dir, :tunnel, peer: peer)
      athanor_id = athanor_of(user.id)

      assert [
               %PairedClient{
                 athanor_id: ^athanor_id,
                 source_kind: "install",
                 source_id: ^peer,
                 tunnel_key: ^key,
                 standing: "active"
               } = row
             ] = installs()

      assert row.user_id == user.id
      assert Link.reach(instance(), peer) == {:standing, row.id}

      # The sign-in's session came through that installation, and says so.
      assert [%Session{via: via}] =
               Arca.Repo.all(from(s in Session, where: s.user_id == ^user.id))

      assert via == row.id

      # From the commit only the roster reaches.
      assert Link.reach(instance(), hex(key())) == :refused
    end

    test "on loopback ends a provisional peer's socket and its reach at the commit, " <>
           "with no control channel open",
         %{dir: dir} do
      peer = hex(key())
      assert Link.reach(instance(), peer) == :provisional
      assert Link.admit(instance(), peer)
      assert Registry.lookup(Sanctum.Link.Channels, {:control, instance().id}) == []
      {socket, ref} = tracked!(peer)

      _user = set_up!(dir, :loopback)

      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      assert Link.reach(instance(), peer) == :refused
      refute Link.admit(instance(), peer)
      assert installs() == []
    end
  end

  describe "a declared restore" do
    # An install key reads joining by the row the restore suspended, its
    # way back, and the socket it held as a standing key ends.
    test "empties the roster: an install key reads joining by its suspended row alone, a key " <>
           "joining by an invitation refuses, and their sockets end" do
      first = People.first!()
      install_key = key()
      invited_key = key()

      row = installed!(first.id, install_key)
      %{invitation: invitation} = invite!(admin(first.id))

      assert Link.reach(instance(), hex(install_key)) == {:standing, row.id}
      assert Link.reach(instance(), hex(invited_key)) == :joining
      {installed, installed_ref} = tracked!(hex(install_key))
      {invited, invited_ref} = tracked!(hex(invited_key))

      {:ok, _restore_id} =
        Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)

      {answer, _log} =
        ExUnit.CaptureLog.with_log(fn -> Cyfr.Instances.Owner.declare_restore(instance()) end)

      assert answer == :ok

      assert_receive {:DOWN, ^installed_ref, :process, ^installed, :killed}
      assert_receive {:DOWN, ^invited_ref, :process, ^invited, :killed}
      assert Link.reach(instance(), hex(install_key)) == :joining
      assert Link.reach(instance(), hex(invited_key)) == :refused
      assert Arca.Repo.get!(PairedClient, row.id).standing == "suspended"

      assert %{redeemed_by: nil, revoked_at: %DateTime{}} =
               Arca.Repo.get!(Invitation, invitation.id)
    end
  end

  describe "invitations" do
    setup do
      first = People.first!()
      %{first: first, ctx: admin(first.id)}
    end

    test "a valid invitation still opens in the app after newer group invitations lapse",
         %{first: first, ctx: ctx} do
      %{code: code} = invite!(ctx)
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Reading group")

      for _ <- 1..16 do
        assert {:ok, _} = Sanctum.Invitations.create(ctx, thread.id)
      end

      assert {:ok, %{ended: true}} =
               Sanctum.SharedThreads.leave(instance(), first.id, thread.id, true)

      assert {:ok, _} = Sanctum.Invitations.lookup(instance(), code)
      assert Link.reach(instance(), hex(key())) == :joining
    end

    test "whether this CYFR is open to joining is read once for a hundred strangers' " <>
           "questions, and a change that opens or shuts it is seen at once",
         %{first: first, ctx: ctx} do
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Reading group")
      for _n <- 1..500, do: {:ok, _} = Sanctum.Invitations.create(ctx, thread.id)
      {:ok, %{ended: true}} = Sanctum.SharedThreads.leave(instance(), first.id, thread.id, true)

      me = self()
      handler = "open-reads-#{System.unique_integer()}"
      query = fn _event, _measures, meta, _config -> send(me, {:query, meta[:source]}) end
      :ok = :telemetry.attach(handler, [:arca, :repo, :query], query, nil)
      on_exit(fn -> :telemetry.detach(handler) end)

      assert Link.reach(instance(), hex(key())) == :refused
      assert "invitations" in queries()

      for _n <- 2..100, do: assert(Link.reach(instance(), hex(key())) == :refused)
      refute "invitations" in queries()
      :ok = :telemetry.detach(handler)

      %{invitation: invitation} = invite!(ctx)
      assert Link.reach(instance(), hex(key())) == :joining
      {:ok, _revoked} = Sanctum.Invitations.revoke(ctx, invitation.id)
      assert Link.reach(instance(), hex(key())) == :refused
      {:ok, _switch} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      assert Link.reach(instance(), hex(key())) == :joining
      :ok = Sanctum.Door.Store.switch_off(instance())
      assert Link.reach(instance(), hex(key())) == :refused
    end

    # Someone removed is on no list here, and an invitation is their one
    # way back: adding their @name to a chat makes that chat's invitation.
    test "an @name of someone removed here asks for this chat's invitation, seating nobody",
         %{dir: dir, first: first, ctx: ctx} do
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      %{hash: entry} = invite!(ctx)
      {:ok, %{user: ben}} = answered_as(dir, account, {:invitation, entry}, :loopback, [])

      {:ok, own} =
        Arca.Doors.find(Prima.Actor.system(instance()), "identifier", account.identifier)

      {:ok, _gone} = Sanctum.Door.Store.remove(instance(), own.id, "allow")
      {:ok, _walked} = Sanctum.Door.reconcile(instance())
      assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance(), ben)

      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Reading group")
      Sanctum.Test.RegistryStub.handles!(%{"ben" => account.identifier}, dir.url)

      assert {:ok, {:invite, "ben"}} =
               Sanctum.SharedThreads.add(instance(), first.id, thread.id, handle: "ben")

      assert {:ok, [%{user_id: seated}]} =
               Sanctum.SharedThreads.people(instance(), first.id, thread.id)

      assert seated == first.id
    end

    test "a member learns that another invitee took the chat link first",
         %{dir: dir, first: first, ctx: ctx} do
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      %{hash: entry} = invite!(ctx)
      {:ok, %{user: member}} = answered_as(dir, account, {:invitation, entry}, :loopback, [])
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Reading group")
      %{hash: hash} = invite!(ctx, thread.id)
      binding = {:browser, "reading-group"}

      {:ok, %{request: request}} =
        SignIn.request(instance(), :sign_in, binding,
          admission: {:invitation, hash},
          entry: :loopback
        )

      answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))
      assert {:ok, _} = answered(dir, {:invitation, hash}, :tunnel, peer: hex(key()))
      result = SignIn.answer(instance(), answer, binding, entry: :loopback)
      assert {:error, _} = Sanctum.SharedThreads.get(instance(), member.id, thread.id)
      assert result |> elem(0) == :error
      assert result == {:error, :invitation_invalid}
    end

    test "a member learns the chat is full and can still use their invitation later",
         %{dir: dir, first: first, ctx: ctx} do
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      %{hash: entry} = invite!(ctx)
      {:ok, _} = answered_as(dir, account, {:invitation, entry}, :loopback, [])
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Reading group")
      %{hash: hash, code: code} = invite!(ctx, thread.id)
      Sanctum.Test.Settings.put("max_people_per_thread", 1)
      result = answered_as(dir, account, {:invitation, hash}, :loopback, [])
      assert {:ok, _} = Sanctum.Invitations.lookup(instance(), code)
      assert result == {:error, :chat_full}
      assert Prima.Refusal.message(:chat_full) == "This chat is full. Ask whoever invited you."
    end

    test "one invitation is answered as this CYFR's link and its browser address, one code",
         %{ctx: ctx} do
      link!(@link)
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})

      assert {:ok, %{invitation: invitation, code: code} = answer} = create(ctx, %{})
      assert answer.invitation_url == @link <> "/invite#" <> code
      assert answer.browser_url == "https://cyfr.example/invite#" <> code
      refute Map.has_key?(answer, :local_only)
      assert %{tunnel_key: nil, thread_id: nil} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "with no link it is the browser address's, and with neither it is not made while " <>
           "the link is on",
         %{ctx: ctx} do
      # No control channel is open in this test.
      nil = Link.link(instance())
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})

      assert {:ok, %{code: code, invitation_url: url} = answer} = create(ctx, %{})
      assert url == "https://cyfr.example/invite#" <> code
      refute Map.has_key?(answer, :browser_url)

      Cyfr.Test.SanctumValues.browser!(nil)
      Prima.Test.Env.put_app_env(:sanctum, :link_secret, String.duplicate("5eed", 16))
      count = Arca.Repo.aggregate(Invitation, :count)

      assert {:error, :link_unavailable} = create(ctx, %{})
      assert Arca.Repo.aggregate(Invitation, :count) == count
    end

    test "while one is open a key on no install row is joining and kept as a request; " <>
           "with none it is refused",
         %{ctx: ctx} do
      peer = hex(key())
      assert Link.reach(instance(), peer) == :refused
      refute Link.admit(instance(), peer)

      %{invitation: invitation} = invite!(ctx)

      assert Link.reach(instance(), peer) == :joining
      assert Link.admit(instance(), peer)
      :sys.get_state(Link)
      assert Link.resolve(instance(), Link.code(peer).code) == {:ok, peer}

      {:ok, _revoked} = Sanctum.Invitations.revoke(ctx, invitation.id)
      assert Link.reach(instance(), peer) == :refused
    end

    test "a newcomer's redemption through a joining key lists the installation in their " <>
           "athanor, and its key stands on that row",
         %{dir: dir, ctx: ctx} do
      key = key()
      peer = hex(key)
      %{invitation: invitation, hash: hash} = invite!(ctx)
      assert Link.reach(instance(), peer) == :joining

      assert {:ok, %{person: %{id: user_id, admission: "invitation"}}} =
               Sanctum.Newcomer.admit(instance(), {:invitation, hash}, account!(dir), peer: peer)

      athanor_id = athanor_of(user_id)

      assert [
               %PairedClient{
                 athanor_id: ^athanor_id,
                 user_id: ^user_id,
                 tunnel_key: ^key,
                 standing: "active"
               } = row
             ] = installs()

      assert Link.reach(instance(), peer) == {:standing, row.id}
      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "a person already here redeems it through a new installation, though the door " <>
           "admits them: the installation is listed and the code spent",
         %{first: first, ctx: ctx} do
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      person = person!()
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), person)
      key = key()
      %{invitation: invitation, hash: hash} = invite!(ctx)

      assert {:ok, %{redeemed_by: redeemed_by}} =
               Sanctum.Invitations.redeem_for(instance(), hash, person.id, hex(key))

      assert redeemed_by == person.id
      athanor_id = athanor_of(person.id)

      assert [%PairedClient{athanor_id: ^athanor_id, tunnel_key: ^key, standing: "active"} = row] =
               installs()

      assert row.user_id == person.id
      assert Link.reach(instance(), hex(key)) == {:standing, row.id}
      assert %{redeemed_at: %DateTime{}} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "a browser spends the same code and installs nothing; then the app's key refuses",
         %{dir: dir, ctx: ctx} do
      peer = hex(key())
      %{invitation: invitation, hash: hash} = invite!(ctx)
      assert Link.reach(instance(), peer) == :joining

      assert {:ok, %{user: %{id: user_id}}} = answered(dir, {:invitation, hash}, :loopback, [])

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
      assert installs() == []
      assert Link.reach(instance(), peer) == :refused

      assert {:error, :invitation_invalid} =
               answered(dir, {:invitation, hash}, :tunnel, peer: peer)
    end

    test "of two who redeem one code one gets in, and the other reads it can no longer be used",
         %{dir: dir, ctx: ctx} do
      [first, second] = [hex(key()), hex(key())]
      %{invitation: invitation, hash: hash} = invite!(ctx)
      [a, b] = [account!(dir), account!(dir)]

      answers =
        [{a, first}, {b, second}]
        |> Enum.map(fn {account, peer} ->
          Task.async(fn ->
            Sanctum.Newcomer.admit(instance(), {:invitation, hash}, account, peer: peer)
          end)
        end)
        |> Task.await_many(15_000)

      assert [{:ok, %{person: %{id: user_id}}}] = Enum.filter(answers, &match?({:ok, _}, &1))
      assert [{:error, :invitation_invalid}] = Enum.filter(answers, &match?({:error, _}, &1))
      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
      assert [%PairedClient{user_id: ^user_id}] = installs()
      assert Prima.Refusal.message(:invitation_invalid) =~ "can no longer be used"
    end

    test "a sign-in through a joining key with no code: a stranger is not invited, a person " <>
           "already here is let in under Devices, and nothing is made",
         %{dir: dir, ctx: ctx} do
      here = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      %{hash: hash} = invite!(ctx)
      assert {:ok, _signed_in} = answered_as(dir, here, {:invitation, hash}, :loopback, [])
      _open = invite!(ctx)
      peer = hex(key())
      assert Link.reach(instance(), peer) == :joining
      people = Arca.Repo.aggregate(User, :count)

      assert {:error, {:not_invited, nil}} = answered(dir, nil, :tunnel, peer: peer)

      assert Prima.Refusal.message({:not_invited, "ben"}) ==
               "@ben is not invited to this CYFR. Ask whoever runs it for an invitation."

      assert {:error, :link_refused} = answered_as(dir, here, nil, :tunnel, peer: peer)
      assert Arca.Repo.aggregate(User, :count) == people
      assert installs() == []
    end

    # A person removed whose app signs in again through the installation
    # they came in by, while the CYFR is open to joining, reads the door's
    # own answer: Devices, where a device already in allows an
    # installation, cannot let them back; an invitation can.
    test "a sign-in through the link of a person removed here is told they are not invited, " <>
           "and nothing is made",
         %{dir: dir, ctx: ctx} do
      ben = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      Sanctum.Test.RegistryStub.handles!(%{"ben" => ben.identifier}, dir.url)
      peer = hex(key())
      %{hash: hash} = invite!(ctx)
      assert {:ok, _signed_in} = answered_as(dir, ben, {:invitation, hash}, :tunnel, peer: peer)
      assert {:standing, _install} = Link.reach(instance(), peer)

      {:ok, own} = Arca.Doors.find(Prima.Actor.system(instance()), "identifier", ben.identifier)
      {:ok, _gone} = Sanctum.Door.Store.remove(instance(), own.id, "allow")
      {:ok, _walked} = Sanctum.Door.reconcile(instance())
      _open = invite!(ctx)
      assert Link.reach(instance(), peer) == :joining
      people = Arca.Repo.aggregate(User, :count)
      listed = installs()

      assert {:error, {:not_invited, "ben"} = refused} =
               answered_as(dir, ben, nil, :tunnel, peer: peer)

      assert Prima.Refusal.message(refused) ==
               "@ben is not invited to this CYFR. Ask whoever runs it for an invitation."

      assert Arca.Repo.aggregate(User, :count) == people
      assert installs() == listed
    end

    test "while the switch is on a newcomer comes in through a joining key with no code, " <>
           "and the installation is listed",
         %{dir: dir, first: first} do
      peer = hex(key())
      assert Link.reach(instance(), peer) == :refused
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      assert Link.reach(instance(), peer) == :joining

      assert {:ok, %{user: %{id: user_id}}} = answered(dir, nil, :tunnel, peer: peer)

      assert [%PairedClient{user_id: ^user_id, source_id: ^peer} = row] = installs()
      assert Link.reach(instance(), peer) == {:standing, row.id}
    end
  end

  describe "a named invitation" do
    setup %{dir: dir} do
      first = People.first!()
      ctx = admin(first.id)
      link!(@link)
      account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
      {:ok, %{invitation: invitation, code: code}} = Sanctum.Invitations.create(ctx, nil, "@ada")
      {:ok, hash} = Sanctum.Invitations.code_hash(code)
      %{first: first, account: account, invitation: invitation, hash: hash}
    end

    test "admits the account the registry names by it, identifier and directory both",
         %{dir: dir, account: account, invitation: invitation, hash: hash} do
      Sanctum.Test.RegistryStub.handles!(%{"ada" => account.identifier}, dir.url)
      peer = hex(key())

      assert Sanctum.Invitations.named(instance(), hash, signer(account, dir)) == :ok

      assert {:ok, %{user: %{id: user_id}}} =
               answered_as(dir, account, {:invitation, hash}, :tunnel, peer: peer)

      assert %{redeemed_by: ^user_id, name: "ada"} = Arca.Repo.get!(Invitation, invitation.id)
      assert [%PairedClient{user_id: ^user_id, source_id: ^peer}] = installs()
    end

    test "another account is refused in words that say so, the invitation unspent and no " <>
           "other way in tried, the switch's neither",
         %{dir: dir, first: first, account: account, invitation: invitation, hash: hash} do
      stranger = DirectoryServer.account!(dir.dir, dir.url)
      Sanctum.Test.RegistryStub.handles!(%{"ada" => stranger.identifier}, dir.url)
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      people = Arca.Repo.aggregate(User, :count)

      assert {:error, {:invitation_for, "ada", {:another, nil}} = refused} =
               answered_as(dir, account, {:invitation, hash}, :tunnel, peer: hex(key()))

      assert Prima.Refusal.message(refused) ==
               "This invitation is for @ada, and you are signed in with another account."

      assert %{redeemed_by: nil, revoked_at: nil} = Arca.Repo.get!(Invitation, invitation.id)
      assert Arca.Repo.aggregate(User, :count) == people
      assert installs() == []
    end

    # Strangers refused at the door hold no code: their sentence's name is
    # no reason to keep a named invitee from the check their code needs.
    test "strangers refused at the door do not spend a named invitee's check",
         %{dir: dir, account: account, hash: hash} do
      Sanctum.Test.RegistryStub.handles!(%{"ada" => account.identifier}, dir.url)
      stranger = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))

      for _n <- 1..60 do
        assert {:error, {:not_invited, _name}} = answered_as(dir, stranger, nil, :loopback, [])
      end

      assert {:ok, %{user: _user}} =
               answered_as(dir, account, {:invitation, hash}, :tunnel, peer: hex(key()))
    end

    test "Create link waits two seconds at most for a registry that does not answer, then " <>
           "shows the link without the note",
         %{first: first} do
      Sanctum.Test.RegistryStub.start!(fn _request -> receive do: (:never -> {200, "{}"}) end)
      began = System.monotonic_time(:millisecond)

      assert {:ok, %{code: _code} = made} =
               Sanctum.Invitations.create(admin(first.id), nil, "slowpoke")

      refute Map.has_key?(made, :unheld)
      assert System.monotonic_time(:millisecond) - began < 5_000
    end

    test "the identifier under another directory is another account",
         %{dir: dir, account: account, hash: hash} do
      Sanctum.Test.RegistryStub.handles!(%{"ada" => account.identifier}, "https://other.example")

      assert Sanctum.Invitations.named(instance(), hash, signer(account, dir)) ==
               {:error, {:invitation_for, "ada", {:another, nil}}}
    end

    test "the refusal names the account that signed by its @name",
         %{dir: dir, account: account, hash: hash} do
      stranger = DirectoryServer.account!(dir.dir, dir.url)

      Sanctum.Test.RegistryStub.handles!(
        %{"ada" => stranger.identifier, "ben" => account.identifier},
        dir.url
      )

      assert {:error, {:invitation_for, "ada", {:another, "ben"}} = refused} =
               Sanctum.Invitations.named(instance(), hash, signer(account, dir))

      assert Prima.Refusal.message(refused) ==
               "This invitation is for @ada, and you are signed in as @ben."
    end

    test "the inviter is told when nobody has the @name yet, and told nothing when someone " <>
           "has it or the registry does not answer",
         %{dir: dir, first: first, account: account} do
      ctx = admin(first.id)
      Sanctum.Test.RegistryStub.handles!(%{"ada" => account.identifier}, dir.url)
      assert {:ok, %{unheld: true}} = Sanctum.Invitations.create(ctx, nil, "nobody-yet")
      assert {:ok, held} = Sanctum.Invitations.create(ctx, nil, "ada")
      refute Map.has_key?(held, :unheld)

      Sanctum.Test.RegistryStub.handles!(%{"nobody-yet" => :close}, dir.url)
      assert {:ok, unanswered} = Sanctum.Invitations.create(ctx, nil, "nobody-yet")
      refute Map.has_key?(unanswered, :unheld)
    end

    test "a name nobody holds, no answer, a malformed one, and too many lookups each refuse " <>
           "in their own words",
         %{dir: dir, account: account, invitation: invitation, hash: hash} do
      Sanctum.Test.RegistryStub.handles!(%{}, dir.url)

      assert {:error, {:invitation_for, "ada", :unheld} = unheld} =
               Sanctum.Invitations.named(instance(), hash, signer(account, dir))

      assert Prima.Refusal.message(unheld) =~ "nobody has that @name yet"

      Sanctum.Test.RegistryStub.handles!(%{"ada" => :close}, dir.url)

      assert {:error, {:invitation_for, "ada", :unchecked} = unchecked} =
               Sanctum.Invitations.named(instance(), hash, signer(account, dir))

      assert Prima.Refusal.message(unchecked) =~ "did not answer in time"

      Sanctum.Test.RegistryStub.start!(fn _request -> {200, "not an answer"} end)

      assert {:error, {:invitation_for, "ada", :malformed} = malformed} =
               Sanctum.Invitations.named(instance(), hash, signer(account, dir))

      assert Prima.Refusal.message(malformed) =~ "could not be read"

      for _spent <- 1..60,
          do: Prima.RateLimiter.check({Sanctum.Invitations, :named, instance().id}, 60, 60_000)

      assert {:error, {:invitation_for, "ada", :busy}} =
               Sanctum.Invitations.named(instance(), hash, signer(account, dir))

      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)
    end
  end

  describe "what ends joining ends the keys joining by it alone, and nobody else's" do
    setup do
      first = People.first!()
      %{first: first, ctx: admin(first.id)}
    end

    test "the code spent", %{dir: dir, first: first, ctx: ctx} do
      %{hash: hash} = invite!(ctx)
      %{joining: joining, socket: socket, standing: standing} = joining_beside_standing!(first)

      assert {:ok, _person} =
               Sanctum.Newcomer.admit(instance(), {:invitation, hash}, account!(dir), [])

      ended!(joining, socket)
      nobody_else!(standing)
    end

    test "the code revoked", %{first: first, ctx: ctx} do
      %{invitation: invitation} = invite!(ctx)
      %{joining: joining, socket: socket, standing: standing} = joining_beside_standing!(first)

      {:ok, _revoked} = Sanctum.Invitations.revoke(ctx, invitation.id)

      ended!(joining, socket)
      nobody_else!(standing)
    end

    test "the code expired, at the link service's next report", %{first: first, ctx: ctx} do
      %{invitation: invitation} = invite!(ctx)

      %{joining: joining, socket: socket, standing: {standing_peer, _} = standing} =
        joining_beside_standing!(first)

      Arca.Repo.update_all(from(i in Invitation, where: i.id == ^invitation.id),
        set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
      )

      # Five seconds on, the answer whether this CYFR is open is read again.
      :ok = Link.opened(instance())
      :ok = Link.reconcile(instance(), %{joining => "relay", standing_peer => "direct"})

      ended!(joining, socket)
      nobody_else!(standing)
    end

    test "its issuer's standing lost: the administrator's mark taken", %{first: first} do
      second = person!()

      assert {:ok, _marked} =
               Sanctum.Tenancy.Users.mark_platform_admin(instance(), second, first.id)

      _open = invite!(admin(first.id))
      %{joining: joining, socket: socket, standing: standing} = joining_beside_standing!(second)

      assert {:ok, _cleared} =
               Sanctum.Tenancy.Users.clear_platform_admin(instance(), first, second.id)

      ended!(joining, socket)
      nobody_else!(standing)
    end

    test "its thread closed by the last leave", %{first: first, ctx: ctx} do
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Link roster")
      _open = invite!(ctx, thread.id)
      %{joining: joining, socket: socket, standing: standing} = joining_beside_standing!(first)

      assert {:ok, %{ended: true}} =
               Sanctum.SharedThreads.leave(instance(), first.id, thread.id, true)

      ended!(joining, socket)
      nobody_else!(standing)
    end

    test "the switch turned off", %{first: first} do
      {:ok, _wildcard} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      %{joining: joining, socket: socket, standing: standing} = joining_beside_standing!(first)

      assert :ok = Sanctum.Door.Store.switch_off(instance())

      ended!(joining, socket)
      nobody_else!(standing)
    end
  end

  describe "an opening" do
    test "revokes an open invitation an app's request bound, and leaves the others; " <>
           "removes the invited rows an older add left in a chat, and no seat" do
      first = People.first!()
      %{invitation: bound} = invite!(admin(first.id))
      %{invitation: open} = invite!(admin(first.id))
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Old adds")
      old = "per_" <> Prima.Digest.sha256_hex("old-add-#{System.unique_integer()}")
      {:ok, _row} = Arca.Test.InvitedRow.write(thread.id, old, first.id)

      Arca.Repo.update_all(from(i in Invitation, where: i.id == ^bound.id),
        set: [tunnel_key: key()]
      )

      assert {:ok, [id]} = Sanctum.Invitations.retire_bound(instance())
      assert id == bound.id
      assert %{revoked_at: %DateTime{}} = Arca.Repo.get!(Invitation, bound.id)
      assert %{revoked_at: nil} = Arca.Repo.get!(Invitation, open.id)

      assert {:ok, views} = Sanctum.Invitations.list(admin(first.id))
      assert %{state: "revoked"} = Enum.find(views, &(&1.id == bound.id))

      assert {:ok, [%{user_id: seated, status: "active"}]} =
               Arca.SharedThreadMembers.list(Arca.Test.Actor.platform(), thread.id)

      assert seated == first.id
    end
  end

  describe "a transition that ends a standing" do
    setup do
      first = People.first!()
      %{first: first, ctx: admin(first.id)}
    end

    test "denying a person ends what their installation holds open, tells the link " <>
           "service to drop it, and refuses it at once" do
      person = person!()
      key = key()
      row = installed!(person.id, key)
      socket = connected!(hex(key), {:standing, row.id})

      assert {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), user!(person.id))

      ended!(hex(key), socket)
    end

    test "an installation stands only while the door admits its person, its row as it was" do
      person = person!()
      key = key()
      {:ok, _gone} = Sanctum.Door.Store.remove(instance(), own_allow(person.id), "allow")

      # The row written while the door admits nobody of its account.
      {:ok, row} =
        Arca.PairedClients.record_install(Arca.Test.Actor.in_athanor(athanor_of(person.id)), %{
          user_id: person.id,
          tunnel_key: key
        })

      assert Link.reach(instance(), hex(key)) == :refused

      Sanctum.Test.People.admit!(person.id)
      :ok = Link.changed(instance(), [hex(key)])
      assert Link.reach(instance(), hex(key)) == {:standing, row.id}
    end

    test "a denied person's installation does not stand, nor once they are allowed again" do
      person = person!()
      key = key()
      _row = installed!(person.id, key)
      assert {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), user!(person.id))
      assert Link.reach(instance(), hex(key)) == :refused

      assert {:ok, _allowed} = Sanctum.Tenancy.Users.allow(instance(), user!(person.id))
      assert Link.reach(instance(), hex(key)) == :refused
    end

    # Beside them, someone nobody blocked: their installation stands
    # through another's block and unblock.
    test "a person blocked by the door and unblocked has no installation that stands, however " <>
           "the block named them, nor one listed since; nobody else's is touched",
         %{first: first, ctx: ctx} do
      standing_key = key()
      standing = installed!(first.id, standing_key)

      for by <- [:person, :identifier] do
        person = person!()
        key = key()
        _row = installed!(person.id, key)
        {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance(), person.id)
        value = if by == :person, do: person.id, else: identifier

        assert {:ok, %{id: deny}} =
                 Sanctum.Gate.call_external("door", ctx, %{"action" => "deny", "value" => value})

        assert Link.reach(instance(), hex(key)) == :refused

        assert {:ok, %{standing: "not_allowed"}} =
                 Sanctum.Gate.call_external("door", ctx, %{
                   "action" => "remove",
                   "id" => deny,
                   "effect" => "deny"
                 })

        assert Link.reach(instance(), hex(key)) == :refused

        # A fresh installation of theirs: the door, not the row, keeps it out.
        fresh = key()
        _row = installed!(person.id, fresh)
        assert Link.reach(instance(), hex(fresh)) == :refused
      end

      assert Link.reach(instance(), hex(standing_key)) == {:standing, standing.id}
    end

    # The block's ending failed, so its row still stands: with the switch
    # on, the deny's removal alone would let the app reach again.
    test "an installation from before a block whose ending failed stands no more after the " <>
           "unblock, with the switch on or off",
         %{ctx: ctx} do
      door = &Sanctum.Gate.call_external("door", ctx, &1)

      for open <- [false, true] do
        person = person!()
        key = key()
        row = installed!(person.id, key)
        if open, do: {:ok, _} = door.(%{"action" => "switch", "open" => true})

        Arca.Repo.query!(
          "CREATE TRIGGER failed_denial BEFORE UPDATE ON users " <>
            "BEGIN SELECT RAISE(ABORT, 'test write unavailable'); END"
        )

        assert {{:error, %Prima.Refusal{}}, _log} =
                 ExUnit.CaptureLog.with_log(fn ->
                   door.(%{"action" => "deny", "value" => person.id})
                 end)

        Arca.Repo.query!("DROP TRIGGER failed_denial")
        assert %{standing: "active"} = Arca.Repo.get!(PairedClient, row.id)

        {:ok, %{blocked: blocked}} = door.(%{"action" => "list"})
        %{id: deny} = Enum.find(blocked, &(&1.person == person.id))
        assert {:ok, _} = door.(%{"action" => "remove", "id" => deny, "effect" => "deny"})

        refute match?({:standing, _row}, Link.reach(instance(), hex(key)))
        refute Arca.Repo.get!(PairedClient, row.id).standing == "active"
      end
    end

    test "a change the store does not answer for throws nobody out: the peer stays until a " <>
           "report reads it" do
      person = person!()
      key = key()
      row = installed!(person.id, key)
      {socket, ref} = connected!(hex(key), {:standing, row.id})

      Arca.Repo.query!("ALTER TABLE paired_clients RENAME TO paired_clients_unread")

      try do
        :ok = Link.changed(instance(), [hex(key)])
        :ok = Link.changed_all(instance())
      after
        Arca.Repo.query!("ALTER TABLE paired_clients_unread RENAME TO paired_clients")
      end

      refute_received {:link_drop, _peer}
      refute_received {:DOWN, ^ref, :process, ^socket, _reason}
      assert Process.alive?(socket)
      assert Link.reach(instance(), hex(key)) == {:standing, row.id}
    end

    test "removing a person's allow ends what their installation holds open, and refuses it " <>
           "at once, though the row stays" do
      person = person!()
      key = key()
      row = installed!(person.id, key)
      socket = connected!(hex(key), {:standing, row.id})

      assert {:ok, _removed} =
               Sanctum.Door.Store.remove(instance(), own_allow(person.id), "allow")

      ended!(hex(key), socket)
      assert %{standing: "active"} = Arca.Repo.get!(PairedClient, row.id)
    end

    # The one question every standing asks: a session and a device of a
    # person the door no longer admits stand no more, before anything of
    # theirs is ended.
    test "a session and a device's standing ask the door: once the allow goes, neither stands" do
      person = person!()
      athanor = athanor_of(person.id)
      token = session_token!(person.id)
      assert {:ok, true} = Sanctum.Caller.stands?(instance(), person.id)
      assert {:ok, _standing} = Sanctum.DeviceCerts.standing(instance(), person.id, athanor)

      {:ok, _removed} = Sanctum.Door.Store.remove(instance(), own_allow(person.id), "allow")

      assert {:error, {:denied, _ctx}} = established(token)

      assert {:error, :not_standing} =
               Sanctum.DeviceCerts.standing(instance(), person.id, athanor)

      assert {:ok, false} = Sanctum.Caller.stands?(instance(), person.id)
    end

    test "removing a person's allow ends at once their sessions, keys and chat seats, a chat " <>
           "left empty closing; the person, their athanor and their " <>
           "installation stay, and the door admits them again by an allow",
         %{first: first} do
      person = person!()
      athanor = athanor_of(person.id)
      _session = Sanctum.TestContext.session!(person.id, "local", athanor)

      {:ok, _key} =
        Sanctum.TestContext.create_key(
          Sanctum.TestContext.session!(person.id, "local", athanor),
          %{name: "Theirs", scope: []}
        )

      row = installed!(person.id, key())
      {:ok, shared} = Sanctum.SharedThreads.create(instance(), first.id, "Plans")

      {:ok, :added} =
        Sanctum.SharedThreads.add(instance(), first.id, shared.id, user_id: person.id)

      {:ok, alone} = Sanctum.SharedThreads.create(instance(), person.id, "Mine")

      {:ok, _removed} = Sanctum.Door.Store.remove(instance(), own_allow(person.id), "allow")
      assert {:ok, %{signed_out: 1, failed: []}} = Sanctum.Door.reconcile(instance())

      refute Arca.Repo.exists?(from(s in Session, where: s.user_id == ^person.id))

      refute Arca.Repo.exists?(
               from(k in Arca.Schemas.ApiKey,
                 where: k.created_by == ^person.id and k.revoked == false
               )
             )

      assert {:ok, [%{user_id: seated}]} =
               Sanctum.SharedThreads.people(instance(), first.id, shared.id)

      assert seated == first.id
      assert %{archived_at: %DateTime{}} = Arca.Repo.get!(Arca.Schemas.Thread, alone.id)

      assert %{status: "active"} = Arca.Repo.get!(User, person.id)
      assert {:ok, %{status: "active"}} = Sanctum.Tenancy.Athanors.get(instance(), athanor)
      assert %{standing: "active"} = Arca.Repo.get!(PairedClient, row.id)

      Sanctum.Test.People.admit!(person.id)
      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), user!(person.id))
    end
  end

  # The allow of the person's own account, the one their admission wrote.
  defp own_allow(user_id) do
    {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance(), user_id)
    {:ok, %{id: id}} = Arca.Doors.find(Prima.Actor.system(instance()), "identifier", identifier)
    id
  end

  # A session of the person at this computer's address: what a browser's
  # cookie carries.
  defp session_token!(user_id) do
    base =
      Sanctum.Context.build(
        instance: instance(),
        user_id: user_id,
        provider: "local",
        permissions: Sanctum.Context.person_permissions(),
        auth_method: :session,
        via: :screen
      )

    {:ok, %{token: token}} = Sanctum.TestContext.create_session(base)
    token
  end

  defp established(token),
    do: Sanctum.Caller.establish(instance(), token, entry: :loopback, via: :screen)
end
