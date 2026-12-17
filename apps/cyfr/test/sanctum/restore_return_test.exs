# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.RestoreReturnTest do
  @moduledoc """
  The way back through the link after a declared restore (`Sanctum.Link`'s
  reach): a key on an install row the restore suspended, and that key
  alone, reaches the joining surface; its device's hello with no code
  signs in that row's own person, as the door admits them, and makes the
  same row active again in the pairing's transaction.

  Nobody else comes in by it: another person at that key, a row removed
  before the backup, a person blocked or removed (whose removal takes the
  suspended row along) and a key on no row are answered as before. Two
  hellos at once make the row active once; a second restore leaves it
  suspended and the way back open; the joining places count it as any
  joining key; and a key whose person never comes back costs nothing but
  its row. An invitation brought by such a key goes the invitation's way.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Schemas.{PairedClient, User}
  alias Sanctum.Link
  alias Sanctum.Test.{DirectoryServer, Devices, People}

  @token String.duplicate("6d", 32)
  @link "cyfr://link/1/4000/restore-return-test"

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
    Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
    on_exit(fn -> Link.changed_all(instance()) end)
    Link.changed_all(instance())
    Arca.Repo.delete_all(User)
    :ok = Link.channel_open(instance(), @link)

    # The administrator, set up through their app's key, and a member let
    # in by an invitation through theirs: each installation on its row.
    admin = app!(dir)
    {:ok, _admitted} = admit(admin, {:setup, @token})
    admin = Map.put(admin, :user, user!(admin))

    member = app!(dir)
    {:ok, _admitted} = admit(member, {:invitation, invite!(admin)})
    member = Map.put(member, :user, user!(member))

    %{dir: dir, admin: admin, member: member}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
  defp key, do: :crypto.strong_rand_bytes(32)
  defp hex(key), do: Base.encode16(key, case: :lower)

  # An account with a device, and the tunnel key of its app here.
  defp app!(dir) do
    account = DirectoryServer.account!(dir.dir, dir.url)
    %{account: account, device: List.last(account.devices), peer: hex(key())}
  end

  defp user!(%{account: account}) do
    {:ok, user} = Sanctum.Tenancy.Users.get_by_identifier(instance(), account.identifier)
    user
  end

  # The device's hello through the app's key on the tunnel, with
  # `admission` (nil, the setup token or an invitation's code), answered:
  # what `Sanctum.DeviceUnlock.admit/5` answers.
  defp admit(%{account: account, device: device, peer: peer}, admission, at \\ nil) do
    peer = at || peer
    client_id = Prima.UUID7.generate_id("pcl")

    with {:ok, request} <-
           Sanctum.DeviceUnlock.hello(
             instance(),
             client_id,
             Devices.hello(account, device, admission),
             :tunnel,
             peer
           ) do
      Sanctum.DeviceUnlock.admit(
        instance(),
        client_id,
        Devices.answer(request, device),
        :tunnel,
        peer
      )
    end
  end

  defp context(%{user: user}) do
    Sanctum.Context.build(
      instance: instance(),
      user_id: user.id,
      athanor_id: People.athanor!(user.id).id,
      provider: "github",
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      platform_admin: true,
      via: :screen
    )
  end

  defp invite!(admin) do
    admin = if Map.has_key?(admin, :user), do: admin, else: Map.put(admin, :user, user!(admin))
    {:ok, %{code: code}} = Sanctum.Invitations.create(context(admin), nil, nil)
    code
  end

  defp restored! do
    {:ok, _marked} = Arca.SecurityTransitions.mark_restore(Prima.Actor.system(instance()), :none)
    {:ok, %{restore_id: _id}} = Arca.SecurityTransitions.restore(instance(), slot: :none)
    :ok = Link.changed_all(instance())
  end

  defp installs(peer) do
    key = Base.decode16!(peer, case: :lower)

    Arca.Repo.all(
      from(p in PairedClient,
        where: p.source_kind == "install" and p.tunnel_key == ^key,
        order_by: [asc: p.inserted_at, asc: p.id]
      )
    )
  end

  defp install!(peer) do
    [row] = installs(peer)
    row
  end

  test "the administrator's app and a member's come back by themselves, on the same row",
       %{admin: admin, member: member} do
    rows = for app <- [admin, member], do: install!(app.peer)
    :ok = restored!()

    for {app, row} <- Enum.zip([admin, member], rows) do
      assert install!(app.peer).standing == "suspended"
      assert Link.reach(instance(), app.peer) == :joining
      assert {:ok, _admitted} = admit(app, nil)
      assert %{id: id, standing: "active", user_id: user_id} = install!(app.peer)
      assert {id, user_id} == {row.id, app.user.id}
      assert Link.reach(instance(), app.peer) == {:standing, row.id}
    end
  end

  test "another person at that key is answered as at any joining key, and the row stays",
       %{dir: dir, admin: admin, member: member} do
    :ok = restored!()

    assert {:error, :link_refused} = admit(member, nil, admin.peer)
    assert {:error, {:not_invited, _name}} = admit(app!(dir), nil, admin.peer)
    assert install!(admin.peer).standing == "suspended"
    assert Link.reach(instance(), admin.peer) == :joining
  end

  test "a row removed before the backup stays out", %{admin: admin, member: member} do
    row = install!(member.peer)
    actor = Prima.Actor.in_athanor(instance(), People.athanor!(member.user.id).id)
    {:ok, _removed} = Arca.PairedClients.remove(actor, row.id)
    :ok = restored!()

    assert install!(member.peer).standing == "removed"
    assert Link.reach(instance(), member.peer) == :refused
    assert {:error, :link_refused} = admit(member, nil)
    assert install!(member.peer).standing == "removed"
    assert {:ok, _admitted} = admit(admin, nil)
  end

  test "a person blocked is not let back, and their row goes with the block",
       %{member: member} do
    :ok = restored!()
    {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), member.user)

    assert Link.reach(instance(), member.peer) == :refused
    assert {:error, {:not_invited, _name}} = admit(member, nil)
    assert install!(member.peer).standing == "revoked"
  end

  test "a person removed from the People page after the restore takes the suspended row along",
       %{member: member} do
    :ok = restored!()
    assert Link.reach(instance(), member.peer) == :joining

    {:ok, own} =
      Arca.Doors.find(Prima.Actor.system(instance()), "identifier", member.account.identifier)

    {:ok, _gone} = Sanctum.Door.Store.remove(instance(), own.id, "allow")
    {:ok, _walked} = Sanctum.Door.reconcile(instance())

    assert install!(member.peer).standing == "revoked"
    assert Link.reach(instance(), member.peer) == :refused
    assert {:error, {:not_invited, _name}} = admit(member, nil)
  end

  test "a key on no row is refused as before, and an app installed after the backup is let " <>
         "in under Devices",
       %{admin: admin} do
    :ok = restored!()
    stranger = hex(key())
    assert Link.reach(instance(), stranger) == :refused

    # While an invitation is open a key on no row is joining, and a person
    # already here who comes through it with no code goes to Devices.
    _code = invite!(admin)
    assert Link.reach(instance(), stranger) == :joining
    assert {:error, :link_refused} = admit(admin, nil, stranger)
    assert installs(stranger) == []
  end

  test "two hellos at once make the row active once", %{admin: admin} do
    row = install!(admin.peer)
    :ok = restored!()

    results =
      [fn -> admit(admin, nil) end, fn -> admit(admin, nil) end]
      |> Enum.map(&Task.async/1)
      |> Task.await_many(15_000)

    assert [{:ok, _first}, {:ok, _second}] = results
    assert [%{id: id, standing: "active"}] = installs(admin.peer)
    assert id == row.id
  end

  test "a second restore leaves the row suspended and the way back open", %{admin: admin} do
    row = install!(admin.peer)
    :ok = restored!()
    :ok = restored!()

    assert install!(admin.peer).standing == "suspended"
    assert Link.reach(instance(), admin.peer) == :joining
    assert {:ok, _admitted} = admit(admin, nil)
    assert Link.reach(instance(), admin.peer) == {:standing, row.id}
  end

  test "the joining places count it as any joining key", %{admin: admin} do
    :ok = restored!()
    _code = invite!(admin)
    # The joining places are the link's, held two minutes each: this test
    # starts from none of this CYFR's and gives back the ones it took.
    held = :sys.get_state(Link).joining
    on_exit(fn -> :sys.replace_state(Link, &%{&1 | joining: held}) end)
    :sys.replace_state(Link, &%{&1 | joining: Map.delete(&1.joining, instance().id)})

    for _n <- 1..16, do: assert(Link.admit(instance(), hex(key())))

    assert Link.reach(instance(), admin.peer) == :joining
    refute Link.admit(instance(), admin.peer)
  end

  test "a key whose person never comes back costs nothing but its row", %{admin: admin} do
    :ok = restored!()

    for _n <- 1..3, do: assert(Link.reach(instance(), admin.peer) == :joining)

    # Its reach is read afresh each time, kept in no memo, and it holds no
    # joining place it did not ask for.
    assert :ets.lookup(Sanctum.Link.Memo, {instance().id, :reach, admin.peer}) == []
    {_activation, joining} = Map.get(:sys.get_state(Link).joining, instance().id, {nil, %{}})
    refute Map.has_key?(joining, admin.peer)
    assert install!(admin.peer).standing == "suspended"
  end

  test "an invitation brought by such a key goes the invitation's way",
       %{admin: admin, member: member} do
    old = install!(member.peer)
    :ok = restored!()
    {:ok, _admitted} = admit(admin, nil)

    assert {:ok, _admitted} = admit(member, {:invitation, invite!(admin)})

    # The invitation lists the installation anew, as it lists any; the row
    # the restore suspended stays as it was.
    [suspended, active] = Enum.sort_by(installs(member.peer), &(&1.id != old.id))
    assert {suspended.id, suspended.standing} == {old.id, "suspended"}
    assert active.standing == "active"
    assert Link.reach(instance(), member.peer) == {:standing, active.id}
  end

  # The person's allow taken away and the door walked, as the People
  # page's Remove does.
  defp remove!(app) do
    {:ok, own} =
      Arca.Doors.find(Prima.Actor.system(instance()), "identifier", app.account.identifier)

    {:ok, _gone} = Sanctum.Door.Store.remove(instance(), own.id, "allow")
    {:ok, _walked} = Sanctum.Door.reconcile(instance())
    :ok
  end

  defp standings(peer), do: Enum.map(installs(peer), & &1.standing)

  # The cases review 3079 tried (R1 to R9), each held to what it saw.
  describe "around the way back" do
    test "a person removed before the restore is not let back by the key, and comes in by an " <>
           "invitation on a new row",
         %{admin: admin, member: member} do
      :ok = remove!(member)
      :ok = restored!()
      assert Link.reach(instance(), member.peer) == :refused

      code = invite!(admin)
      assert {:error, {:not_invited, _name}} = admit(member, nil)
      assert {:ok, _admitted} = admit(member, {:invitation, code})
      assert Enum.sort(standings(member.peer)) == ["active", "suspended"]
    end

    test "a person removed after the restore and invited again comes in by the invitation",
         %{admin: admin, member: member} do
      :ok = restored!()
      :ok = remove!(member)
      code = invite!(admin)
      assert {:error, {:not_invited, _name}} = admit(member, nil)
      assert {:ok, _admitted} = admit(member, {:invitation, code})
      assert {:standing, _row} = Link.reach(instance(), member.peer)
    end

    test "a person blocked before the restore is refused, and once unblocked is sent to " <>
           "Devices, or comes in by an invitation",
         %{admin: admin, member: member} do
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), member.user)
      :ok = restored!()
      assert Link.reach(instance(), member.peer) == :refused
      assert {:error, {:not_invited, _name}} = admit(member, nil)

      {:ok, _allowed} = Sanctum.Tenancy.Users.allow(instance(), user!(member))
      :ok = Link.changed_all(instance())
      assert Link.reach(instance(), member.peer) == :refused
      code = invite!(admin)
      assert {:error, :link_refused} = admit(member, nil)
      assert {:ok, _admitted} = admit(member, {:invitation, code})
    end

    test "a person blocked and unblocked after the restore is sent to Devices",
         %{admin: admin, member: member} do
      :ok = restored!()
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), member.user)
      {:ok, _allowed} = Sanctum.Tenancy.Users.allow(instance(), user!(member))
      :ok = Link.changed_all(instance())

      assert standings(member.peer) == ["revoked"]
      assert Link.reach(instance(), member.peer) == :refused
      _code = invite!(admin)
      assert {:error, :link_refused} = admit(member, nil)
    end

    test "a hello begun before the restore and answered after it comes back on the same row",
         %{member: member} do
      row = install!(member.peer)
      client_id = Prima.UUID7.generate_id("pcl")

      {:ok, request} =
        Sanctum.DeviceUnlock.hello(
          instance(),
          client_id,
          Devices.hello(member.account, member.device, nil),
          :tunnel,
          member.peer
        )

      :ok = restored!()

      assert {:ok, _admitted} =
               Sanctum.DeviceUnlock.admit(
                 instance(),
                 client_id,
                 Devices.answer(request, member.device),
                 :tunnel,
                 member.peer
               )

      assert %{id: id, standing: "active"} = install!(member.peer)
      assert id == row.id
    end

    test "a removal between the hello and its answer refuses it, and the row goes",
         %{member: member} do
      :ok = restored!()
      client_id = Prima.UUID7.generate_id("pcl")

      {:ok, request} =
        Sanctum.DeviceUnlock.hello(
          instance(),
          client_id,
          Devices.hello(member.account, member.device, nil),
          :tunnel,
          member.peer
        )

      :ok = remove!(member)

      assert {:error, {:not_invited, _name}} =
               Sanctum.DeviceUnlock.admit(
                 instance(),
                 client_id,
                 Devices.answer(request, member.device),
                 :tunnel,
                 member.peer
               )

      assert standings(member.peer) == ["revoked"]
    end

    test "a chat's invitation in the returning hello lists the installation anew",
         %{admin: admin, member: member} do
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), admin.user.id, "Restore chat")
      :ok = restored!()
      {:ok, %{code: code}} = Sanctum.Invitations.create(context(admin), thread.id, nil)

      assert {:ok, _admitted} = admit(member, {:invitation, code})
      assert Enum.sort(standings(member.peer)) == ["active", "suspended"]
      assert {:standing, _row} = Link.reach(instance(), member.peer)
    end

    test "of two rows of one key, a newer one removed on Devices keeps the older one out",
         %{admin: admin, member: member} do
      :ok = restored!()
      assert {:ok, _admitted} = admit(member, {:invitation, invite!(admin)})
      new = Enum.find(installs(member.peer), &(&1.standing == "active"))
      actor = Prima.Actor.in_athanor(instance(), People.athanor!(member.user.id).id)
      {:ok, _removed} = Arca.PairedClients.remove(actor, new.id)
      :ok = Link.changed_all(instance())

      assert Link.reach(instance(), member.peer) == :refused
      assert {:error, :link_refused} = admit(member, nil)
      assert Enum.sort(standings(member.peer)) == ["removed", "suspended"]
    end

    test "after a second restore that found two rows of one key, the newest comes back",
         %{admin: admin, member: member} do
      :ok = restored!()
      assert {:ok, _admitted} = admit(member, {:invitation, invite!(admin)})
      newest = Enum.find(installs(member.peer), &(&1.standing == "active"))
      :ok = restored!()
      assert standings(member.peer) == ["suspended", "suspended"]

      assert {:ok, _admitted} = admit(member, nil)
      assert %{standing: "active"} = Enum.find(installs(member.peer), &(&1.id == newest.id))
      assert {:standing, id} = Link.reach(instance(), member.peer)
      assert id == newest.id
    end
  end
end
