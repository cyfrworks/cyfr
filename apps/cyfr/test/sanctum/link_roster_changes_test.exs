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
  here, lists the installation in the redeemer's athanor.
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
    Prima.Test.Env.put_app_env(:sanctum, :setup_token, @token)
    Prima.Test.Env.put_app_env(:sanctum, :directory_url, dir.url)

    # A reach is memoized for as long as a running server keeps it, so
    # only a change that drops the memo is seen before the bound runs out.
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
    on_exit(fn -> Link.changed_all() end)
    Link.changed_all()

    # The installation holds no person inside this test's transaction.
    Arca.Repo.delete_all(User)
    %{dir: dir}
  end

  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # A socket the tunnel listener opened for `peer`, tracked before this
  # answers.
  defp tracked!(peer) do
    test = self()

    socket =
      spawn(fn ->
        :ok = Link.track(peer, self())
        send(test, {:tracked, self()})
        receive do: (:never -> :ok)
      end)

    assert_receive {:tracked, ^socket}
    {socket, Process.monitor(socket)}
  end

  # The link the link service sent when its channel opened, held by this
  # test as the open channel. No call forgets a link once received (only
  # a restart does), so the one held before is put back in its memo.
  defp link!(text) do
    held = Link.link()
    on_exit(fn -> put_link(held) end)
    :ok = Link.channel_open(text)
  end

  defp no_link! do
    held = Link.link()
    on_exit(fn -> put_link(held) end)
    put_link(nil)
  end

  defp put_link(nil), do: :ets.delete(Sanctum.Link.Memo, :link)
  defp put_link(text), do: :ets.insert(Sanctum.Link.Memo, {:link, text})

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
      SignIn.request(:sign_in, binding, admission: {:setup, @token}, entry: entry)

    answer = DirectoryServer.passkey_answer(request, account, hd(account.passkeys))

    assert {:ok, %{user: user, session_token: _token}} =
             SignIn.answer(answer, binding, Keyword.put(opts, :entry, entry))

    user
  end

  # The administrator's context in their own athanor, as the console
  # holds it.
  defp admin(user_id) do
    Sanctum.Context.build(
      user_id: user_id,
      athanor_id: athanor_of(user_id),
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      platform_admin: true
    )
  end

  defp create(ctx, args),
    do: Sanctum.Gate.call_external("invitation", ctx, Map.put(args, "action", "create"))

  defp private!(ctx, key) do
    {:ok, %{invitation: invitation, code: code}} =
      Sanctum.Invitations.create(ctx, nil, nil, Link.request(hex(key)))

    {:ok, hash} = Sanctum.Invitations.code_hash(code)
    %{invitation: invitation, hash: hash}
  end

  describe "setup" do
    test "through the tunnel lists the peer's installation in the first person's athanor, " <>
           "and the peer then stands on that row",
         %{dir: dir} do
      key = key()
      peer = hex(key)
      assert Link.reach(peer) == :provisional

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
      assert Link.reach(peer) == {:standing, row.id}

      # The sign-in's session came through that installation, and says so.
      assert [%Session{via: via}] =
               Arca.Repo.all(from(s in Session, where: s.user_id == ^user.id))

      assert via == row.id

      # From the commit only the roster reaches.
      assert Link.reach(hex(key())) == :refused
    end

    test "on loopback ends a provisional peer's socket and its reach at the commit, " <>
           "with no control channel open",
         %{dir: dir} do
      peer = hex(key())
      assert Link.reach(peer) == :provisional
      assert Link.admit(peer)
      assert Registry.lookup(Sanctum.Link.Channels, :control) == []
      {socket, ref} = tracked!(peer)

      _user = set_up!(dir, :loopback)

      assert_receive {:DOWN, ^ref, :process, ^socket, :killed}
      assert Link.reach(peer) == :refused
      refute Link.admit(peer)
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
        Arca.PairedClients.record_install(Prima.Actor.in_athanor(athanor_of(first.id)), %{
          user_id: first.id,
          tunnel_key: install_key
        })

      %{invitation: invitation} = private!(admin(first.id), invited_key)

      assert Link.reach(hex(install_key)) == {:standing, row.id}
      assert Link.reach(hex(invited_key)) == {:standing, nil}
      {installed, installed_ref} = tracked!(hex(install_key))
      {invited, invited_ref} = tracked!(hex(invited_key))

      {:ok, _restore_id} = Arca.SecurityTransitions.mark_restore(Prima.Actor.system())

      {answer, _log} =
        ExUnit.CaptureLog.with_log(fn -> Cyfr.Application.declared_restore() end)

      assert answer == :ignore

      assert_receive {:DOWN, ^installed_ref, :process, ^installed, :killed}
      assert_receive {:DOWN, ^invited_ref, :process, ^invited, :killed}
      assert Link.reach(hex(install_key)) == :refused
      assert Link.reach(hex(invited_key)) == :refused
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

      assert url == Sanctum.shared_address() <> "/invite#" <> code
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

      assert Link.reach(hex(key)) == {:standing, nil}
      assert Link.admit(hex(key))
      assert Link.reach(other) == :refused
      refute Link.admit(other)
    end

    # Its installation asks before its request is sent back, so it was
    # refused a moment before the invitation names it.
    test "a key refused a moment before its private invitation is made stands at once",
         %{ctx: ctx} do
      key = key()
      assert Link.reach(hex(key)) == :refused
      refute Link.admit(hex(key))

      _private = private!(ctx, key)

      assert Link.reach(hex(key)) == {:standing, nil}
      assert Link.admit(hex(key))
    end

    test "no private invitation is made while no link was received", %{ctx: ctx} do
      no_link!()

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
      assert Link.reach(peer) == {:standing, nil}

      assert {:ok, %{person: %{id: user_id, admission: "invitation"}}} =
               Sanctum.Newcomer.admit({:invitation, hash}, account!(dir))

      athanor_id = athanor_of(user_id)

      assert [
               %PairedClient{
                 athanor_id: ^athanor_id,
                 user_id: ^user_id,
                 tunnel_key: ^key,
                 standing: "active"
               } = row
             ] = installs()

      assert Link.reach(peer) == {:standing, row.id}
      assert %{redeemed_by: ^user_id} = Arca.Repo.get!(Invitation, invitation.id)
    end

    test "a person already here redeems it, though the door admits them: the installation " <>
           "is listed in their athanor and the invitation spent",
         %{first: first, ctx: ctx} do
      {:ok, _allow} = Sanctum.Door.Store.allow("wildcard", "*", first.id)

      {:ok, person} =
        People.linked(%{
          id: "github|https://github.com|link-roster-#{System.unique_integer([:positive])}",
          provider: "github"
        })

      assert {:ok, :allowed} = Sanctum.Door.admit_person(person)
      key = key()
      peer = hex(key)
      %{invitation: invitation, hash: hash} = private!(ctx, key)
      assert Link.reach(peer) == {:standing, nil}

      assert {:ok, %{redeemed_by: redeemed_by}} =
               Sanctum.Invitations.redeem_for(hash, person.id)

      assert redeemed_by == person.id
      athanor_id = athanor_of(person.id)

      assert [%PairedClient{athanor_id: ^athanor_id, tunnel_key: ^key, standing: "active"} = row] =
               installs()

      assert row.user_id == person.id
      assert Link.reach(peer) == {:standing, row.id}
      assert %{redeemed_at: %DateTime{}} = Arca.Repo.get!(Invitation, invitation.id)
    end
  end
end
