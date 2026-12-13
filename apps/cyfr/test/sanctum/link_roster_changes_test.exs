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
  roster: install keys and private invitations' keys refuse, and their
  sockets end. A browser invitation is answered at the shared address as
  before; a private one, made from an installation's request, admits that
  key alone and at once, though it was refused a moment before, is
  answered as the link with `/invite#<code>`, is refused while no link
  was received, and its redemption, by a newcomer or by a person already
  here, lists the installation in the redeemer's athanor; it is redeemed
  through that installation alone, and anywhere else is no invitation and
  stays unspent. Every transition that ends an installation's standing or
  a private invitation's (a denial, an allow, the administrator's mark
  taken, a thread archived) ends what the key holds open, tells the link
  service to drop it and refuses it at once.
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

  defp private!(ctx, key, thread_id \\ nil) do
    {:ok, %{invitation: invitation, code: code}} =
      Sanctum.Invitations.create(ctx, thread_id, nil, Link.request(hex(key)))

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

  # A sign-in answered at `entry`, through `peer` when it is the
  # tunnel's, under `admission`, by a new account: what SignIn.answer/4
  # answers.
  defp answered(dir, admission, entry, opts) do
    account = DirectoryServer.add_passkey!(dir.dir, DirectoryServer.account!(dir.dir, dir.url))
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
    test "empties the roster: an install key and a private invitation's key refuse, " <>
           "and their sockets end" do
      first = People.first!()
      install_key = key()
      invited_key = key()

      {:ok, row} =
        Arca.PairedClients.record_install(Arca.Test.Actor.in_athanor(athanor_of(first.id)), %{
          user_id: first.id,
          tunnel_key: install_key
        })

      %{invitation: invitation} = private!(admin(first.id), invited_key)

      assert Link.reach(instance(), hex(install_key)) == {:standing, row.id}
      assert Link.reach(instance(), hex(invited_key)) == {:standing, nil}
      {installed, installed_ref} = tracked!(hex(install_key))
      {invited, invited_ref} = tracked!(hex(invited_key))

      {:ok, _restore_id} =
        Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)

      {answer, _log} =
        ExUnit.CaptureLog.with_log(fn -> Cyfr.Instances.Owner.declare_restore(instance()) end)

      assert answer == :ok

      assert_receive {:DOWN, ^installed_ref, :process, ^installed, :killed}
      assert_receive {:DOWN, ^invited_ref, :process, ^invited, :killed}
      assert Link.reach(instance(), hex(install_key)) == :refused
      assert Link.reach(instance(), hex(invited_key)) == :refused
      assert Arca.Repo.get!(PairedClient, row.id).standing == "suspended"
      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)
    end
  end

  describe "invitations" do
    setup do
      first = People.first!()
      %{first: first, ctx: admin(first.id)}
    end

    test "a browser invitation is answered at the shared address, bound to no installation, " <>
           "with a link received",
         %{ctx: ctx} do
      link!(@link)

      assert {:ok, %{invitation: invitation, code: code, invitation_url: url}} =
               create(ctx, %{})

      assert url == Sanctum.shared_address(instance()) <> "/invite#" <> code
      assert %{tunnel_key: nil} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "a private invitation admits its request's key alone, and is answered as the link",
         %{ctx: ctx} do
      link!(@link)
      key = key()
      other = hex(key())

      assert {:ok, %{invitation: invitation, code: code, invitation_url: url} = answer} =
               create(ctx, %{"request" => Link.request(hex(key))})

      assert url == @link <> "/invite#" <> code
      refute Map.has_key?(answer, :local_only)
      assert %{tunnel_key: ^key, thread_id: nil} = Arca.Repo.get!(Invitation, invitation.id)

      assert Link.reach(instance(), hex(key)) == {:standing, nil}
      assert Link.admit(instance(), hex(key))
      assert Link.reach(instance(), other) == :refused
      refute Link.admit(instance(), other)
    end

    # Its installation asks before its request is sent back, so it was
    # refused a moment before the invitation names it.
    test "a key refused a moment before its private invitation is made stands at once",
         %{ctx: ctx} do
      key = key()
      assert Link.reach(instance(), hex(key)) == :refused
      refute Link.admit(instance(), hex(key))

      _private = private!(ctx, key)

      assert Link.reach(instance(), hex(key)) == {:standing, nil}
      assert Link.admit(instance(), hex(key))
    end

    test "no private invitation is made while no link was received", %{ctx: ctx} do
      # No control channel is open in this test.
      nil = Link.link(instance())

      assert {:error, :link_unavailable} =
               create(ctx, %{"request" => Link.request(hex(key()))})

      assert Arca.Repo.aggregate(Invitation, :count) == 0
    end

    test "a newcomer's redemption lists the installation in their athanor, " <>
           "and its key stands on that row",
         %{dir: dir, ctx: ctx} do
      key = key()
      peer = hex(key)
      %{invitation: invitation, hash: hash} = private!(ctx, key)
      assert Link.reach(instance(), peer) == {:standing, nil}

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

    test "a person already here redeems it, though the door admits them: the installation " <>
           "is listed in their athanor and the invitation spent",
         %{first: first, ctx: ctx} do
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)

      {:ok, person} =
        People.linked(%{
          id: "github|https://github.com|link-roster-#{System.unique_integer([:positive])}",
          provider: "github"
        })

      assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), person)
      key = key()
      peer = hex(key)
      %{invitation: invitation, hash: hash} = private!(ctx, key)
      assert Link.reach(instance(), peer) == {:standing, nil}

      assert {:ok, %{redeemed_by: redeemed_by}} =
               Sanctum.Invitations.redeem_for(instance(), hash, person.id, peer)

      assert redeemed_by == person.id
      athanor_id = athanor_of(person.id)

      assert [%PairedClient{athanor_id: ^athanor_id, tunnel_key: ^key, standing: "active"} = row] =
               installs()

      assert row.user_id == person.id
      assert Link.reach(instance(), peer) == {:standing, row.id}
      assert %{redeemed_at: %DateTime{}} = Arca.Repo.get!(Invitation, invitation.id)
    end
  end

  describe "a private invitation is redeemed through its installation alone" do
    setup do
      first = People.first!()
      %{first: first, ctx: admin(first.id)}
    end

    test "by a newcomer: with no peer or another's it is no invitation and stays unspent, " <>
           "and through its own installation it admits",
         %{dir: dir, ctx: ctx} do
      key = key()
      peer = hex(key)
      other = hex(key())
      %{invitation: invitation, hash: hash, code: code} = private!(ctx, key)

      # The invitation page, as it reads the code.
      assert {:error, :invitation_invalid} = Sanctum.Invitations.lookup(instance(), code, nil)
      assert {:error, :invitation_invalid} = Sanctum.Invitations.lookup(instance(), code, other)
      assert {:ok, _shown} = Sanctum.Invitations.lookup(instance(), code, peer)

      for wrong <- [nil, other] do
        assert {:error, :invitation_invalid} =
                 Sanctum.Newcomer.admit(instance(), {:invitation, hash}, account!(dir),
                   peer: wrong
                 )
      end

      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)
      assert installs() == []

      assert {:ok, %{person: %{id: user_id}}} =
               Sanctum.Newcomer.admit(instance(), {:invitation, hash}, account!(dir), peer: peer)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "by a sign-in: on this machine's own entry, though it names the peer, and through " <>
           "another peer it is refused, and through its own installation it signs the " <>
           "newcomer in",
         %{dir: dir, ctx: ctx} do
      key = key()
      peer = hex(key)
      %{invitation: invitation, hash: hash} = private!(ctx, key)

      assert {:error, :invitation_invalid} =
               answered(dir, {:invitation, hash}, :loopback, peer: peer)

      # Another peer, on no install row, is told it is not on the list.
      assert {:error, :link_refused} =
               answered(dir, {:invitation, hash}, :tunnel, peer: hex(key()))

      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)

      assert {:ok, %{user: %{id: user_id}}} =
               answered(dir, {:invitation, hash}, :tunnel, peer: peer)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
    end

    # A session through the tunnel stands only on its peer's install row: a
    # sign-in through a peer on none, under an invitation whose redemption
    # lists no installation, is refused before anything is redeemed or
    # made, and the invitation made for that installation still admits.
    test "by a sign-in through a peer on no install row: a browser invitation spends " <>
           "nothing and makes no one; the peer's own signs the newcomer in",
         %{dir: dir, ctx: ctx} do
      key = key()
      peer = hex(key)
      %{invitation: private, hash: private_hash} = private!(ctx, key)
      {:ok, %{invitation: browser, code: code}} = Sanctum.Invitations.create(ctx, nil)
      {:ok, browser_hash} = Sanctum.Invitations.code_hash(code)
      assert Link.reach(instance(), peer) == {:standing, nil}
      people = Arca.Repo.aggregate(User, :count)

      assert {:error, :link_refused} =
               answered(dir, {:invitation, browser_hash}, :tunnel, peer: peer)

      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, browser.id)
      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, private.id)
      assert Arca.Repo.aggregate(User, :count) == people
      assert installs() == []

      assert {:ok, %{user: %{id: user_id}, session_token: _token}} =
               answered(dir, {:invitation, private_hash}, :tunnel, peer: peer)

      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, private.id)
      assert [%PairedClient{user_id: ^user_id, tunnel_key: ^key}] = installs()
    end

    test "by a person already here: with no peer or another's it is no invitation and " <>
           "stays unspent, and through its own installation it is spent",
         %{first: first, ctx: ctx} do
      {:ok, _allow} = Sanctum.Door.Store.allow(instance(), "wildcard", "*", first.id)
      person = person!()
      key = key()
      %{invitation: invitation, hash: hash} = private!(ctx, key)

      for wrong <- [nil, hex(key())] do
        assert {:error, :invitation_invalid} =
                 Sanctum.Invitations.redeem_for(instance(), hash, person.id, wrong)
      end

      assert %{redeemed_by: nil} = Arca.Repo.get!(Invitation, invitation.id)
      assert installs() == []

      assert {:ok, %{redeemed_by: redeemed_by}} =
               Sanctum.Invitations.redeem_for(instance(), hash, person.id, hex(key))

      assert redeemed_by == person.id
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

    test "allowing a person again ends an installation they still held" do
      person = person!()
      assert {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), user!(person.id))
      key = key()
      row = installed!(person.id, key)
      socket = connected!(hex(key), {:standing, row.id})

      assert {:ok, _allowed} = Sanctum.Tenancy.Users.allow(instance(), user!(person.id))

      ended!(hex(key), socket)
    end

    test "the administrator's mark taken ends the private invitations they issued " <>
           "naming no thread",
         %{first: first} do
      second = person!()

      assert {:ok, _marked} =
               Sanctum.Tenancy.Users.mark_platform_admin(instance(), second, first.id)

      key = key()
      _private = private!(admin(first.id), key)
      socket = connected!(hex(key), {:standing, nil})

      assert {:ok, _cleared} =
               Sanctum.Tenancy.Users.clear_platform_admin(instance(), first, second.id)

      ended!(hex(key), socket)
    end

    test "a thread closed by its last leave ends the private invitations its people issued for it",
         %{first: first, ctx: ctx} do
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), first.id, "Link roster")
      key = key()
      _private = private!(ctx, key, thread.id)
      socket = connected!(hex(key), {:standing, nil})

      assert {:ok, %{ended: true}} =
               Sanctum.SharedThreads.leave(instance(), first.id, thread.id, true)

      ended!(hex(key), socket)
    end
  end
end
