# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.AthanorMemberDoorToolsTest do
  @moduledoc """
  The tenancy verbs through the MCP registry: `athanor.*` and `door.*` —
  who may call them, what they answer, and what they never leak.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Refusals
  alias Sanctum.Context
  alias Sanctum.Tenancy.{Athanors, Users}
  alias Sanctum.Test.DirectoryServer
  alias Sanctum.Test.RegistryStub

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    n = System.unique_integer([:positive])

    # People of accounts, each with their own athanor; `ops` carries the
    # platform administrator's mark.
    [alice, bob, ops] =
      for name <- ["alice", "bob", "ops"] do
        {:ok, user} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|#{name}-#{n}",
            provider: "github",
            email: "#{name}#{n}@example.com",
            verified: true
          })

        user.id
      end

    {:ok, _} = Sanctum.TestContext.ensure_platform(ops)

    ctx = fn user_id, athanor_id, opts ->
      Context.build(
        instance: instance(),
        user_id: user_id,
        athanor_id: athanor_id,
        provider: "github",
        permissions: [:*],
        scope: :athanor,
        auth_method: Keyword.get(opts, :auth_method, :session),
        authenticated: true,
        platform_admin: Keyword.get(opts, :platform_admin, false),
        via: :screen
      )
    end

    {:ok, alice: alice, bob: bob, ops: ops, ctx: ctx, n: n}
  end

  defp call(ctx, tool, args), do: Sanctum.Gate.call_external(tool, ctx, args)

  defp instance, do: Arca.Test.SuiteBoot.instance()

  test "an API key cannot patch an athanor's settings or retry its fill",
       %{alice: alice, ctx: ctx} do
    k = ctx.(alice, personal!(alice).id, auth_method: :api_key)

    for args <- [
          %{"action" => "settings", "settings" => %{"theme" => "dark"}},
          %{"action" => "provision"}
        ] do
      assert {:error, msg} = call(k, "athanor", args)
      assert Refusals.render(msg) =~ "person's act"
    end
  end

  test "door.* is the operator's: refused for a person, open to an admin; a person stands on an entry",
       %{alice: alice, ops: ops, ctx: ctx, n: n} do
    person = ctx.(alice, Sanctum.TestContext.athanor_id(), [])

    assert {:error, %Prima.Refusal{stage: :admission, reason: :platform_admin_required}} =
             call(person, "door", %{"action" => "list"})

    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    assert {:ok, %{entries: []}} = call(admin, "door", %{"action" => "list"})

    # A person stands on an entry naming their account, or on `*`: carol's
    # names none yet.
    {:ok, carol} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|carol-#{n}",
        provider: "github",
        email: "carol#{n}@example.com",
        verified: true
      })

    assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance(), carol)

    # Allows name an identifier or `*`, never a person or an address.
    identifier = "per_" <> Prima.Digest.sha256_hex("door-op-#{n}")

    assert {:ok, %{kind: "identifier", effect: "allow", note: "friend"}} =
             call(admin, "door", %{"action" => "allow", "value" => identifier, "note" => "friend"})

    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance(), identifier)

    assert {:ok, %{kind: "wildcard"}} =
             call(admin, "door", %{"action" => "allow", "value" => "*"})

    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), carol)

    for value <- [carol.id, "carol#{n}@example.com", "github|https://github.com|carol-#{n}"] do
      assert {:error, {:invalid_argument, _}} =
               call(admin, "door", %{"action" => "allow", "value" => value}),
             "door.allow took #{value}"
    end

    # A deny names a person and ejects them, sticky against `*`.
    assert {:ok, %{kind: "person", effect: "deny", ejected: 0, id: deny_id}} =
             call(admin, "door", %{"action" => "deny", "value" => carol.id})

    assert {:error, :denied} = Sanctum.Door.admit_person(instance(), carol)
    assert {:ok, %{status: "denied"}} = Users.get(instance(), carol.id)

    # `*` is not denied, and an address is not a person.
    for value <- ["*", "carol#{n}@example.com"] do
      assert {:error, {:invalid_argument, _}} =
               call(admin, "door", %{"action" => "deny", "value" => value}),
             "door.deny took #{value}"
    end

    # The platform administrator is never denied.
    assert {:error, msg} = call(admin, "door", %{"action" => "deny", "value" => ops})
    assert Refusals.render(msg) =~ "platform administrator"
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), %{id: ops})

    # Removing the deny lets the person back: nobody is left denied with no
    # entry to say why.
    assert {:ok, %{removed: true, restored: 1}} =
             call(admin, "door", %{"action" => "remove", "id" => deny_id, "effect" => "deny"})

    assert {:ok, %{status: "active"}} = Users.get(instance(), carol.id)
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), carol)
  end

  # A person of an account with their own athanor, denied by an entry of
  # their account's identifier, with the athanor cap set to the active
  # athanors left, so reopening theirs is refused.
  defp denied_at_cap!(admin, n) do
    {:ok, carol} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|capped-#{n}",
        provider: "github",
        email: "capped#{n}@example.com",
        verified: true
      })

    {:ok, identifier} = Users.identifier(instance(), carol.id)

    assert {:ok, %{effect: "deny", ejected: 0, id: deny_id}} =
             call(admin, "door", %{"action" => "deny", "value" => identifier})

    {:ok, count} = Athanors.count(instance())
    Cyfr.Test.Settings.put("max_athanors", count)
    {carol, identifier, deny_id}
  end

  defp not_restored(done, user_id),
    do:
      "#{done}, but 1 of 1 denied people were not restored and stay denied — #{user_id}: " <>
        "This server holds as many athanors as it may — ask its operator"

  test "door.allow answers a restore the athanor cap refuses, in its class, and the person stays denied",
       %{ops: ops, ctx: ctx, n: n} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    {carol, identifier, _deny_id} = denied_at_cap!(admin, n)

    assert {:error, %Prima.Refusal{class: :rate_limited, message: message}} =
             call(admin, "door", %{"action" => "allow", "value" => identifier})

    assert message ==
             not_restored("The allow is written; they still may not sign in here", carol.id)

    assert {:ok, %{status: "denied"}} = Users.get(instance(), carol.id)

    assert [%{effect: "allow"}] =
             Enum.filter(
               elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1),
               &(&1.value == identifier)
             )
  end

  test "door.remove of a deny answers a restore the athanor cap refuses, in its class, and the person stays denied",
       %{ops: ops, ctx: ctx, n: n} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    {carol, identifier, deny_id} = denied_at_cap!(admin, n)

    assert {:error, %Prima.Refusal{class: :rate_limited, message: message}} =
             call(admin, "door", %{"action" => "remove", "id" => deny_id, "effect" => "deny"})

    assert message ==
             not_restored("The entry is removed; they still may not sign in here", carol.id)

    assert {:ok, %{status: "denied"}} = Users.get(instance(), carol.id)

    assert [] =
             Enum.filter(
               elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1),
               &(&1.value == identifier)
             )
  end

  test "door.deny on a member whose slot a successor took answers the ownership refusal, and writes and ejects nothing",
       %{alice: alice, ops: ops, ctx: ctx} do
    # A claimant runs and this member took a slot; its restore is
    # registered before each change.
    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    :ok = Arca.ControlPlane.reset(instance())
    node = "door-deny-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance(), node, 60_000)

    # A successor takes the slot over while this member still reads it held.
    {1, _} =
      Arca.Repo.update_all(
        Arca.Schemas.Lease,
        set: [owner: node <> "#boot_b", generation: slot.generation + 1]
      )

    assert Arca.ControlPlane.held?(instance())
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    assert {:error, %Prima.Refusal{class: :not_owner, reason: :not_owner, message: message}} =
             call(admin, "door", %{"action" => "deny", "value" => alice})

    assert message == "This server does not currently own its control plane — retry shortly"

    assert [] =
             Enum.filter(
               elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1),
               &(&1.value == alice)
             )

    assert {:ok, %{status: "active"}} = Users.get(instance(), alice)
  end

  test "door.resolve rejecting a request on a member whose slot a successor took answers the ownership refusal, and removes nothing",
       %{ops: ops, ctx: ctx, n: n} do
    identifier = "per_" <> Prima.Digest.sha256_hex("resolve-owner-#{n}")

    {:ok, :created, request} =
      Sanctum.Door.Store.request(instance(), "identifier", identifier, ops)

    :ok = Cyfr.Test.Lease.keep!()
    Prima.Test.Env.put_app_env(:arca, :control_plane_claim_enabled, true)
    :ok = Arca.ControlPlane.reset(instance())
    node = "door-resolve-#{System.unique_integer([:positive])}"
    {:ok, slot} = Arca.ControlPlane.take(instance(), node, 60_000)

    {1, _} =
      Arca.Repo.update_all(
        Arca.Schemas.Lease,
        set: [owner: node <> "#boot_b", generation: slot.generation + 1]
      )

    assert Arca.ControlPlane.held?(instance())
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    assert {:error, %Prima.Refusal{class: :not_owner, reason: :not_owner, message: message}} =
             call(admin, "door", %{
               "action" => "resolve",
               "id" => request.id,
               "decision" => "reject"
             })

    assert message == "This server does not currently own its control plane — retry shortly"
    assert {:ok, %{id: id, status: "requested"}} = Sanctum.Door.Store.get(instance(), request.id)
    assert id == request.id
  end

  # A session the door's verdict issued to `user_id`.
  defp session_for(user_id, email) do
    ctx =
      Context.build(
        instance: instance(),
        user_id: user_id,
        email: email,
        provider: "github",
        authenticated: true,
        permissions: [:read],
        via: :screen
      )

    {:ok, session} =
      Sanctum.Session.create(ctx,
        generation_snapshot: Sanctum.TestContext.snapshot!(ctx),
        address: Sanctum.private_address(instance())
      )

    session
  end

  test "door.remove refuses the platform administrator's own allow, in words, and leaves it",
       %{ops: ops, ctx: ctx} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    {:ok, identifier} = Users.identifier(instance(), ops)

    {:ok, %{id: own}} =
      Sanctum.Door.Store.allow(instance(), "identifier", identifier, ops, note: "setup")

    assert {:error, reason} =
             call(admin, "door", %{"action" => "remove", "id" => own, "effect" => "allow"})

    assert Refusals.render(reason) ==
             "That allow lets this server's platform administrator sign in, so it is never removed"

    assert {:ok, %{id: ^own}} = Sanctum.Door.Store.get(instance(), own)
  end

  test "door.remove of an allow through the gate ejects the remote person it admitted, and only them",
       %{alice: alice, bob: bob, ops: ops, ctx: ctx, n: n} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    # Two remote people, their heads fresh at this home as the CYFR
    # sign-in leaves them, so the door issued each a session.
    tls = DirectoryServer.tls()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    directory = DirectoryServer.start!(tls)

    [{dave, dave_identifier}, {erin, erin_identifier}] =
      for _name <- ["dave", "erin"] do
        identity = DirectoryServer.account!(directory.dir, directory.url)

        {:ok, user} =
          Sanctum.Test.People.remote(
            %{
              id: "cyfr|" <> identity.url <> "|" <> identity.identifier,
              provider: "cyfr"
            },
            %{
              identifier: identity.identifier,
              directory_url: identity.url,
              head_hash: DirectoryServer.head(identity)
            }
          )

        _head = DirectoryServer.cached!(identity)
        {user, identity.identifier}
      end

    assert {:ok, %{effect: "allow", id: dave_allow}} =
             call(admin, "door", %{"action" => "allow", "value" => dave_identifier})

    assert {:ok, %{effect: "allow"}} =
             call(admin, "door", %{"action" => "allow", "value" => erin_identifier})

    # The people of the setup stand on entries naming their accounts, as
    # their admissions wrote them.
    for user_id <- [alice, bob, ops] do
      {:ok, identifier} = Users.identifier(instance(), user_id)
      {:ok, _} = Sanctum.Door.Store.allow(instance(), "identifier", identifier, ops)
    end

    # What the door issued: a session for each.
    dave_session = session_for(dave.id, nil)
    erin_session = session_for(erin.id, nil)
    alice_session = session_for(alice, "alice#{n}@example.com")

    assert {:ok, _} = Sanctum.Session.load(instance(), dave_session.token, :screen)

    assert {:ok, %{id: ^dave_allow, removed: true, ejected: 1}} =
             call(admin, "door", %{"action" => "remove", "id" => dave_allow, "effect" => "allow"})

    assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance(), dave)

    assert {:error, :invalid_session} =
             Sanctum.Session.load(instance(), dave_session.token, :screen)

    # The people other entries still admit keep what they hold.
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), erin)
    assert {:ok, _} = Sanctum.Session.load(instance(), erin_session.token, :screen)
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), %{id: alice})
    assert {:ok, _} = Sanctum.Session.load(instance(), alice_session.token, :screen)

    # Closing a door is not denying a person.
    assert {:ok, %{status: "active"}} = Users.get(instance(), dave.id)
  end

  test "door.* allows, denies, lists and resolves a person identifier, which the cyfr door is judged by",
       %{ops: ops, ctx: ctx, n: n} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    identifier = "per_" <> Prima.Digest.sha256_hex("door-tools-#{n}")

    # An unadmitted remote newcomer waits for the operator as an identifier.
    assert {:error, {:door, :not_allowed}} =
             Sanctum.Door.sign_in_identifier(instance(), identifier, nil)

    assert {:ok, %{requests: requests}} = call(admin, "door", %{"action" => "requests"})

    assert [%{id: request_id, kind: "identifier"}] =
             Enum.filter(requests, &(&1.value == identifier))

    assert {:ok, %{kind: "identifier", status: "allowed"}} =
             call(admin, "door", %{
               "action" => "resolve",
               "id" => request_id,
               "decision" => "allow"
             })

    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance(), identifier)

    # Its shape names its kind; a value of no kind is refused.
    other = "per_" <> Prima.Digest.sha256_hex("door-tools-other-#{n}")

    assert {:ok, %{kind: "identifier", effect: "allow", message: "Sign-in is allowed."}} =
             call(admin, "door", %{"action" => "allow", "value" => other})

    # The entry's own note is the administrator's, never part of what the
    # door says it did.
    noted = "per_" <> Prima.Digest.sha256_hex("door-tools-noted-#{n}")

    assert {:ok, %{note: "met at the fair", message: "Sign-in is allowed."}} =
             call(admin, "door", %{
               "action" => "allow",
               "value" => noted,
               "note" => "met at the fair"
             })

    assert {:error, {:invalid_argument, message}} =
             call(admin, "door", %{"action" => "allow", "value" => "per_x"})

    assert message =~ "person identifier"

    # A deny by identifier ejects the remote person the door admitted under
    # it, and is sticky against `*`.
    user = remote!(identifier)
    assert {:ok, _} = call(admin, "door", %{"action" => "allow", "value" => "*"})
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), user)

    assert {:ok, %{effect: "deny", kind: "identifier", ejected: 0}} =
             call(admin, "door", %{"action" => "deny", "value" => identifier})

    assert {:error, :denied} = Sanctum.Door.admit_person(instance(), user)
    assert {:error, :denied} = Sanctum.Door.admit_identifier(instance(), identifier)
    assert {:ok, %{status: "denied"}} = Users.get(instance(), user.id)

    # The list names the person a deny names, whose disk an administrator
    # may remove, and no person beside an allow.
    assert {:ok, %{entries: entries}} = call(admin, "door", %{"action" => "list"})
    assert %{kind: "identifier", person: person} = Enum.find(entries, &(&1.value == identifier))
    assert person == user.id
    refute Map.has_key?(Enum.find(entries, &(&1.value == other)), :person)

    # Allowing the identifier again restores the person.
    assert {:ok, %{effect: "allow", restored: 1}} =
             call(admin, "door", %{"action" => "allow", "value" => identifier})

    assert {:ok, %{status: "active"}} = Users.get(instance(), user.id)
    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance(), user)
  end

  test "door.deny of an identifier no person here holds withdraws its invitations from every shared thread",
       %{alice: alice, ops: ops, ctx: ctx, n: n} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    identifier = "per_" <> Prima.Digest.sha256_hex("door-invited-#{n}")

    {:ok, %{id: plans}} = Sanctum.SharedThreads.create(instance(), alice, "Plans #{n}")
    {:ok, %{id: trip}} = Sanctum.SharedThreads.create(instance(), alice, "Trip #{n}")

    for thread <- [plans, trip] do
      assert {:ok, :added} =
               Sanctum.SharedThreads.add(instance(), alice, thread, identifier: identifier)

      assert {:ok, people} = Sanctum.SharedThreads.people(instance(), alice, thread)
      assert %{status: "invited"} = Enum.find(people, &(&1[:identifier] == identifier))
    end

    assert {:ok, %{effect: "deny", kind: "identifier", ejected: 0, invites_withdrawn: 2}} =
             call(admin, "door", %{"action" => "deny", "value" => identifier})

    # A deny of someone who never joined names no person: no disk is theirs.
    assert {:ok, %{entries: entries}} = call(admin, "door", %{"action" => "list"})
    refute Map.has_key?(Enum.find(entries, &(&1.value == identifier)), :person)

    # The seat does not outlive the eject: each thread's people no longer
    # name the identifier, and alice still sits in both.
    for thread <- [plans, trip] do
      assert {:ok, people} = Sanctum.SharedThreads.people(instance(), alice, thread)
      refute Enum.any?(people, &(&1[:identifier] == identifier))
      assert Enum.any?(people, &(&1[:user_id] == alice))
    end
  end

  test "door.allow and door.deny take a handle: the entry keeps the identifier it names, labelled with the handle",
       %{ops: ops, ctx: ctx} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    # A handle's answer is read at the directory it names: a scripted one.
    tls = DirectoryServer.tls()
    DirectoryServer.listen!()
    DirectoryServer.seam!(tls)
    directory = DirectoryServer.start!(tls)

    [first, second] =
      for _n <- 1..2, do: DirectoryServer.account!(directory.dir, directory.url).identifier

    RegistryStub.handles!(%{"alice" => first, "bob" => second}, directory.url)

    assert {:ok, %{kind: "identifier", effect: "allow", value: ^first, label: "alice"}} =
             call(admin, "door", %{"action" => "allow", "value" => "@alice"})

    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance(), first)

    assert {:ok, %{kind: "identifier", effect: "deny", value: ^second, label: "bob"}} =
             call(admin, "door", %{"action" => "deny", "value" => "@bob"})

    # The list shows the label where there is one, and no label key where
    # there is none.
    assert {:ok, _} = call(admin, "door", %{"action" => "allow", "value" => "*"})
    assert {:ok, %{entries: entries}} = call(admin, "door", %{"action" => "list"})
    assert %{label: "alice"} = Enum.find(entries, &(&1.value == first))
    assert %{label: "bob"} = Enum.find(entries, &(&1.value == second))
    refute Map.has_key?(Enum.find(entries, &(&1.value == "*")), :label)

    # The registry gives the handle to the second identifier: the entry
    # still names the first, and admits only them.
    RegistryStub.handles!(%{"alice" => second}, directory.url)
    assert {:ok, %{entries: entries}} = call(admin, "door", %{"action" => "list"})
    assert [%{value: ^first}] = Enum.filter(entries, &(&1[:label] == "alice"))
    assert {:ok, :allowed} = Sanctum.Door.admit_identifier(instance(), first)
    assert {:error, :denied} = Sanctum.Door.admit_identifier(instance(), second)
  end

  test "a handle the registry does not resolve is refused through the gate in its own sentence, and nothing is written",
       %{ops: ops, ctx: ctx} do
    admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
    before = elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1)

    RegistryStub.handles!(%{"alice" => :close})

    ExUnit.CaptureLog.capture_log(fn ->
      assert {:error, reason} = call(admin, "door", %{"action" => "allow", "value" => "@alice"})
      assert %{reason: :registry_unavailable, class: :unavailable} = Refusals.classify(reason)
    end)

    RegistryStub.handles!(%{})
    assert {:error, reason} = call(admin, "door", %{"action" => "deny", "value" => "@nobody"})

    assert Refusals.render(reason) ==
             "No account with that name yet: check the spelling, or ask them to make one."

    assert {:error, {:invalid_argument, message}} =
             call(admin, "door", %{"action" => "allow", "value" => "@Not-A-Handle"})

    assert message =~ "not a handle"

    assert elem({:ok, _} = Sanctum.Door.Store.list(instance()), 1) == before
  end

  test "athanor.get answers a caller not its person the same for an open, an archived and a missing athanor; its person hears archived",
       %{alice: alice, bob: bob, ctx: ctx, n: n} do
    open = personal!(bob)

    {:ok, carol} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|carol-#{n}",
        provider: "github",
        email: "carol#{n}@example.com",
        verified: true
      })

    closed = personal!(carol.id)
    %{status: "archived"} = Sanctum.TestContext.archive!(closed.id)
    missing = Prima.UUID7.generate_id("ath")

    a = ctx.(alice, personal!(alice).id, [])

    # The refusal names what the caller named and nothing else, so with
    # the name taken out the three answers are one.
    for id <- [open.id, closed.id, missing] do
      assert {:error, {:not_found, "Athanor", ^id}} =
               call(a, "athanor", %{"action" => "get", "athanor" => id}),
             "athanor.get told a caller not its person something of #{id}"
    end

    # Its person hears that it is archived, and still reads it.
    c = ctx.(carol.id, closed.id, [])

    assert {:ok, %{status: "archived"}} =
             call(c, "athanor", %{"action" => "get", "athanor" => closed.id})

    assert {:error, {:invalid_argument, "That athanor is archived"}} =
             call(c, "athanor", %{
               "action" => "settings",
               "settings" => %{"theme" => "dark"},
               "athanor" => closed.id
             })
  end

  test "an archived athanor refuses every mutation by id, for its person and for an operator; its person reads it, and an operator not its person is answered as for a missing athanor",
       %{alice: alice, ops: ops, ctx: ctx} do
    personal = personal!(alice)
    %{status: "archived"} = Sanctum.TestContext.archive!(personal.id)
    a = ctx.(alice, personal.id, [])
    operator = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    for {who, refused} <- [{a, "archived"}, {operator, "not found"}],
        args <- [
          %{"action" => "settings", "settings" => %{"aqua" => %{"answer_mode" => "all"}}},
          %{"action" => "provision"}
        ] do
      assert {:error, msg} = call(who, "athanor", Map.put(args, "athanor", personal.id))

      assert Refusals.render(msg) =~ refused,
             "athanor.#{args["action"]} ran on an archived athanor"
    end

    {:ok, unchanged} = Athanors.get(instance(), personal.id)
    assert Athanors.settings(unchanged) == Athanors.settings(personal)

    # Reads still answer its person, whole.
    assert {:ok, %{status: "archived"}} =
             call(a, "athanor", %{"action" => "get", "athanor" => personal.id})

    # An operator who is not its person hears nothing of it, not even that
    # it is archived: their capability is over the instance, not an
    # athanor, and the read answers as it does for an athanor that does not
    # exist.
    missing = "ath_" <> Prima.UUID7.generate()

    for named <- [personal.id, missing] do
      assert {:error, {:not_found, "Athanor", ^named}} =
               call(operator, "athanor", %{"action" => "get", "athanor" => named})
    end
  end

  test "a denied person's own athanor is archived by deny at the door and reopened by removing the deny",
       %{alice: alice, ops: ops, ctx: ctx} do
    personal = personal!(alice)

    # The door verbs are the operator's platform-scope acts: they run under
    # the server's own transitions and need no standing in the athanor they
    # close and reopen.
    operator = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

    assert {:ok, %{effect: "deny", ejected: 0, id: deny_id, message: denied}} =
             call(operator, "door", %{"action" => "deny", "value" => alice})

    # The owner says what the deny took, which every caller shows as it is.
    assert denied == "Sign-in is denied: 0 people signed out and 0 invitations withdrawn."

    assert {:ok, %{status: "denied"}} = Users.get(instance(), alice)
    assert {:ok, %{status: "archived"}} = Athanors.get(instance(), personal.id)

    # The athanor is not the operator's, so get refuses them as it refuses
    # anyone else, as for an athanor that does not exist.
    assert {:error, msg} =
             call(operator, "athanor", %{"action" => "get", "athanor" => personal.id})

    assert Refusals.render(msg) =~ "not found"

    assert {:ok, %{status: "archived"}} = Athanors.get(instance(), personal.id)

    # Removing the deny at the door reopens it, and she focuses it again.
    assert {:ok, %{removed: true, restored: 1, message: removed}} =
             call(operator, "door", %{"action" => "remove", "id" => deny_id, "effect" => "deny"})

    # Letting her back says what does not come back, and, read from the door
    # after it, that no allow admits her yet.
    assert removed ==
             "The entry is removed; they still may not sign in here. Their own athanor is " <>
               "reopened; thread seats removed by the deny are not restored."

    assert {:ok, %{status: "active"}} = Users.get(instance(), alice)
    assert {:ok, %{status: "active"}} = Athanors.get(instance(), personal.id)
    assert {:ok, %{athanor_id: focused}} = Context.focus(ctx.(alice, nil, []), personal.id)
    assert focused == personal.id
  end

  describe "athanor.get names the athanor each caller may work in" do
    # A platform context's wider scope stops at the athanor the call names:
    # only the athanor's person reaches it there.
    test "a person reads the athanor they name", %{alice: alice, ctx: ctx} do
      a = ctx.(alice, Sanctum.TestContext.athanor_id(), [])
      %{id: athanor_id} = personal!(alice)

      assert {:ok, %{id: ^athanor_id}} =
               call(a, "athanor", %{"action" => "get", "athanor" => athanor_id})
    end

    test "a platform context reads its person's own athanor, and opens no other",
         %{alice: alice, ops: ops} do
      %{id: theirs} = personal!(alice)

      operator =
        Sanctum.TestContext.platform(
          user_id: ops,
          permissions: [:*],
          auth_method: :session,
          platform_admin: true
        )

      # Another person's: the platform scope and the capability open nothing.
      assert {:error, {:not_found, "Athanor", ^theirs}} =
               call(operator, "athanor", %{"action" => "get", "athanor" => theirs})

      %{id: athanor_id} = personal!(ops)

      assert {:ok, %{id: ^athanor_id}} =
               call(operator, "athanor", %{"action" => "get", "athanor" => athanor_id})
    end

    test "an athanor the store cannot read is unavailable, never not found",
         %{alice: alice, ctx: ctx} do
      a = ctx.(alice, Sanctum.TestContext.athanor_id(), [])
      %{id: athanor_id} = personal!(alice)

      Arca.Repo.query!("ALTER TABLE athanors RENAME TO athanors_unavailable")

      assert {:error, {:unavailable, "Storage"}} =
               call(a, "athanor", %{"action" => "get", "athanor" => athanor_id})
    end
  end

  # The person's own athanor, made with them by their admission.
  defp personal!(user_id) do
    {:ok, athanor} = Athanors.get_by_owner(instance(), user_id)
    athanor
  end

  # A person whose keys another CYFR holds, admitted here under the CYFR
  # sign-in identity `identifier` names.
  defp remote!(identifier) do
    {:ok, user} =
      Sanctum.Test.People.remote(
        %{
          id: "cyfr|https://dir.example|" <> identifier,
          provider: "cyfr"
        },
        %{
          identifier: identifier,
          directory_url: "https://dir.example",
          head_hash: Prima.Digest.sha256("head-" <> identifier)
        }
      )

    user
  end

  describe "what a change of the door says it did" do
    # A session of the person `user_id`, as a sign-in makes one.
    defp session_for(user_id) do
      ctx =
        Context.build(
          instance: instance(),
          user_id: user_id,
          provider: "github",
          authenticated: true,
          permissions: [:read],
          via: :screen
        )

      {:ok, session} =
        Sanctum.Session.create(ctx,
          generation_snapshot: Sanctum.TestContext.snapshot!(ctx),
          address: Sanctum.private_address(instance())
        )

      session
    end

    defp live_sessions(user_id) do
      {:ok, sessions} = Arca.SessionStorage.list_live(instance(), user_id)
      length(sessions)
    end

    setup %{ops: ops, ctx: ctx, alice: alice, bob: bob} do
      for id <- [alice, bob, ops] do
        {:ok, identifier} = Users.identifier(instance(), id)
        {:ok, _} = Sanctum.Door.Store.allow(instance(), "identifier", identifier, ops)
      end

      {:ok, identifier} = Users.identifier(instance(), alice)
      admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
      %{admin: admin, identifier: identifier}
    end

    # The id of the entry naming `value`.
    defp entry_id(value) do
      {:ok, rows} = Sanctum.Door.Store.list(instance())
      Enum.find(rows, &(&1.value == value)).id
    end

    defp removal(id, effect), do: %{"action" => "remove", "id" => id, "effect" => effect}

    for verb <- ["deny", "remove"] do
      test "a #{verb} counts no sign-out of a session that had already expired",
           %{admin: admin, alice: alice, identifier: identifier} do
        session_for(alice)

        Arca.Repo.query!(
          "UPDATE sessions SET expires_at = '2020-01-01 00:00:00.000000' WHERE user_id = ?",
          [alice]
        )

        assert live_sessions(alice) == 0

        args =
          if unquote(verb) == "deny",
            do: %{"action" => "deny", "value" => alice},
            else: removal(entry_id(identifier), "allow")

        assert {:ok, %{message: message, ejected: 0}} = call(admin, "door", args)
        assert message =~ "0 people"
      end
    end

    test "a removal whose sign-out ended the sessions but not the keys says both halves",
         %{admin: admin, alice: alice, identifier: identifier} do
      {:ok, athanor} = Athanors.get_by_owner(instance(), alice)
      own = %{Sanctum.TestContext.local() | user_id: alice, athanor_id: athanor.id}
      {:ok, _} = Sanctum.TestContext.create_key(own, %{name: "kept", scope: ["execute"]})
      session_for(alice)

      Arca.Repo.query!(
        "CREATE TRIGGER failed_keys BEFORE UPDATE OF revoked ON api_keys " <>
          "BEGIN SELECT RAISE(ABORT, 'test write unavailable'); END"
      )

      result =
        ExUnit.CaptureLog.with_log(fn ->
          call(admin, "door", removal(entry_id(identifier), "allow"))
        end)
        |> elem(0)

      assert live_sessions(alice) == 0
      assert {:ok, _kept} = Sanctum.ApiKey.get(own, "kept")
      assert {:error, %Prima.Refusal{message: message}} = result
      assert message =~ "#{alice}: signed out, but their API keys could not be retired"
      assert message =~ "(1 person signed out)"
    end

    test "a removal of * while the people's identities cannot be read says who could not be " <>
           "checked stays signed in, and is no clean receipt",
         %{admin: admin, alice: alice, identifier: identifier} do
      session_for(alice)
      {:ok, %{id: wildcard}} = call(admin, "door", %{"action" => "allow", "value" => "*"})
      {:ok, _} = call(admin, "door", removal(entry_id(identifier), "allow"))
      Arca.Repo.query!("ALTER TABLE person_identities RENAME TO offline_identities")

      result =
        ExUnit.CaptureLog.with_log(fn -> call(admin, "door", removal(wildcard, "allow")) end)
        |> elem(0)

      Arca.Repo.query!("ALTER TABLE offline_identities RENAME TO person_identities")

      assert {:error, :not_found} = Sanctum.Door.Store.get(instance(), wildcard)
      assert live_sessions(alice) == 1
      assert {:error, %Prima.Refusal{message: message}} = result
      assert message =~ "could not be checked"
      assert message =~ "stay signed in until"
      refute message =~ "could not be signed out"

      assert {:ok, %{unchecked: unchecked}} = Sanctum.Door.reconcile(instance())
      assert unchecked == 0
    end

    test "a reconcile counts the people it could not check, by id, and leaves them signed in",
         %{alice: alice, identifier: identifier} do
      session_for(alice)
      {:ok, _} = Sanctum.Door.Store.remove(instance(), entry_id(identifier), "allow")
      Arca.Repo.query!("ALTER TABLE person_identities RENAME TO offline_identities")

      walked =
        ExUnit.CaptureLog.with_log(fn -> Sanctum.Door.reconcile(instance()) end) |> elem(0)

      Arca.Repo.query!("ALTER TABLE offline_identities RENAME TO person_identities")

      assert live_sessions(alice) == 1
      assert {:ok, %{signed_out: 0, failed: [], unchecked: unchecked, unread: false}} = walked
      assert unchecked >= 1
    end

    test "a removal whose people could not be read says how many is not known, never one person",
         %{admin: admin, alice: alice, bob: bob, identifier: identifier} do
      {:ok, %{id: wildcard}} = call(admin, "door", %{"action" => "allow", "value" => "*"})
      {:ok, theirs} = Users.identifier(instance(), bob)
      for who <- [alice, bob], do: session_for(who)

      for value <- [identifier, theirs],
          do: {:ok, _} = call(admin, "door", removal(entry_id(value), "allow"))

      Arca.Repo.query!("ALTER TABLE users RENAME TO offline_users")

      result =
        ExUnit.CaptureLog.with_log(fn -> call(admin, "door", removal(wildcard, "allow")) end)
        |> elem(0)

      Arca.Repo.query!("ALTER TABLE offline_users RENAME TO users")

      for who <- [alice, bob], do: assert(live_sessions(who) == 1)
      assert {:error, %Prima.Refusal{message: message}} = result
      assert message =~ "the people here could not all be read, so it is not known how many"
      assert message =~ "stay signed in until"
      refute message =~ "1 could not"
    end

    test "removing one of two denies says the other still holds, naming it",
         %{admin: admin, alice: alice, identifier: identifier} do
      {:ok, _} = call(admin, "door", %{"action" => "deny", "value" => identifier})
      {:ok, _} = call(admin, "door", %{"action" => "deny", "value" => alice})

      assert {:ok, %{message: message}} =
               call(admin, "door", removal(entry_id(identifier), "deny"))

      assert {:error, :denied} = Sanctum.Door.admit_person(instance(), %{id: alice})
      assert message =~ "they stay denied: the deny of #{alice} still holds"
    end

    test "an allow whose restore the athanor cap refuses, while a deny of the person holds, " <>
           "never says sign-in is allowed",
         %{admin: admin, alice: alice, identifier: identifier} do
      {:ok, _} = call(admin, "door", %{"action" => "deny", "value" => alice})
      {:ok, count} = Athanors.count(instance())
      Cyfr.Test.Settings.put("max_athanors", count)

      assert {:error, %Prima.Refusal{message: message}} =
               call(admin, "door", %{"action" => "allow", "value" => identifier})

      assert {:error, :denied} = Sanctum.Door.admit_person(instance(), %{id: alice})
      refute message =~ "Sign-in is allowed"
      assert message =~ "they stay denied: the deny of #{alice} still holds"
    end

    test "a deny that could not sign a person out still counts the invitations it withdrew",
         %{admin: admin, alice: alice, bob: bob, identifier: identifier} do
      # An invitation of alice's account, made while she was denied, which
      # she still holds once she may sign in again.
      {:ok, _} = call(admin, "door", %{"action" => "deny", "value" => alice})
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), bob, "Review")

      assert {:ok, :added} =
               Sanctum.SharedThreads.add(instance(), bob, thread.id, identifier: identifier)

      {:ok, _} = call(admin, "door", removal(entry_id(alice), "deny"))
      {:ok, rows} = Sanctum.SharedThreads.people(instance(), bob, thread.id)
      assert Enum.any?(rows, &(&1[:identifier] == identifier and &1.status == "invited"))
      session_for(alice)

      Arca.Repo.query!(
        "CREATE TRIGGER failed_signout BEFORE DELETE ON sessions " <>
          "BEGIN SELECT RAISE(ABORT, 'test write unavailable'); END"
      )

      result =
        ExUnit.CaptureLog.with_log(fn ->
          call(admin, "door", %{"action" => "deny", "value" => alice})
        end)
        |> elem(0)

      assert live_sessions(alice) == 1
      {:ok, rows} = Sanctum.SharedThreads.people(instance(), bob, thread.id)
      refute Enum.any?(rows, &(&1[:identifier] == identifier and &1.status == "invited"))
      assert {:error, %Prima.Refusal{message: message}} = result
      assert message =~ "1 invitation withdrawn"
    end

    test "door.list refuses when the administrators cannot be read, never an empty roster",
         %{admin: admin} do
      assert {:ok, %{admins: [_ | _]}} = call(admin, "door", %{"action" => "list"})
      Arca.Repo.query!("ALTER TABLE users RENAME TO offline_users")

      result =
        ExUnit.CaptureLog.with_log(fn ->
          Sanctum.Providers.Door.handle(admin, %{"action" => "list"})
        end)
        |> elem(0)

      Arca.Repo.query!("ALTER TABLE offline_users RENAME TO users")
      assert {:error, _refused} = result
    end

    test "an allow of the account while a deny of the person still holds says they stay denied, " <>
           "naming that deny",
         %{admin: admin, alice: alice, identifier: identifier} do
      {:ok, %{id: deny_id}} = call(admin, "door", %{"action" => "deny", "value" => alice})

      assert {:ok, %{message: message}} =
               call(admin, "door", %{"action" => "allow", "value" => identifier})

      assert {:error, :denied} = Sanctum.Door.admit_person(instance(), %{id: alice})
      refute message =~ "Sign-in is allowed"
      assert message =~ "stay denied"
      assert message =~ alice
      assert is_binary(deny_id)
    end

    test "a sign-out is counted once, from what this call ended: a second deny, and a second " <>
           "administrator's, signs nobody out",
         %{admin: admin, alice: alice, bob: bob, ops: ops, ctx: ctx, identifier: identifier} do
      for _ <- 1..3, do: session_for(alice)
      assert live_sessions(alice) == 3
      deny = %{"action" => "deny", "value" => identifier}

      assert {:ok, %{message: first}} = call(admin, "door", deny)
      assert live_sessions(alice) == 0
      assert first =~ "1 person signed out"

      assert {:ok, %{message: again}} = call(admin, "door", deny)
      assert again =~ "0 people signed out"

      {:ok, row} = Users.get(instance(), bob)
      {:ok, _} = Users.mark_platform_admin(instance(), row, ops)
      other = ctx.(bob, Sanctum.TestContext.athanor_id(), platform_admin: true)
      assert {:ok, %{message: theirs}} = call(other, "door", deny)
      assert theirs =~ "0 people signed out"
    end

    test "successive removals of allows count only the people each one signed out",
         %{admin: admin, alice: alice, bob: bob} do
      for who <- [alice, bob] do
        session_for(who)
        {:ok, identifier} = Users.identifier(instance(), who)
        {:ok, %{id: id}} = call(admin, "door", %{"action" => "allow", "value" => identifier})
        {:ok, own} = Sanctum.Door.Store.list(instance())

        # The setup's allow of the same identifier goes first, so this one
        # is the last that admits them.
        for %{id: other, value: ^identifier} <- own,
            other != id,
            do: {:ok, _} = Sanctum.Door.Store.remove(instance(), other, "allow")

        assert {:ok, %{message: message}} =
                 call(admin, "door", %{"action" => "remove", "id" => id, "effect" => "allow"})

        assert live_sessions(who) == 0
        assert message =~ "1 person the door no longer admits signed out"
      end
    end

    test "a removal whose sign-out fails says the entry is removed and who was not signed out",
         %{admin: admin, alice: alice, identifier: identifier} do
      session_for(alice)
      {:ok, own} = Sanctum.Door.Store.list(instance())
      [%{id: id}] = for %{value: ^identifier} = entry <- own, do: entry

      Arca.Repo.query!(
        "CREATE TRIGGER failed_retirement BEFORE DELETE ON sessions " <>
          "BEGIN SELECT RAISE(ABORT, 'test write unavailable'); END"
      )

      result =
        ExUnit.CaptureLog.with_log(fn ->
          call(admin, "door", %{"action" => "remove", "id" => id, "effect" => "allow"})
        end)
        |> elem(0)

      assert live_sessions(alice) == 1
      assert {:error, :not_found} = Sanctum.Door.Store.get(instance(), id)
      assert {:error, %Prima.Refusal{message: message}} = result
      assert message =~ "The entry is removed, but"
      assert message =~ "could not be signed out"
      assert message =~ alice
      refute message =~ "1 person"
    end

    test "a deny of the person counts the invitations it withdrew",
         %{admin: admin, alice: alice, bob: bob, identifier: identifier} do
      {:ok, _} = call(admin, "door", %{"action" => "deny", "value" => alice})
      {:ok, thread} = Sanctum.SharedThreads.create(instance(), bob, "Review")

      assert {:ok, :added} =
               Sanctum.SharedThreads.add(instance(), bob, thread.id, identifier: identifier)

      {:ok, %{message: message}} = call(admin, "door", %{"action" => "deny", "value" => alice})
      assert message =~ "1 invitation withdrawn"

      {:ok, rows} = Sanctum.SharedThreads.people(instance(), bob, thread.id)
      refute Enum.any?(rows, &(&1[:identifier] == identifier and &1.status == "invited"))
    end
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action of door answers" do
    test "every action of door declares what it answers" do
      assert Enum.all?(declared_tool().operations, &match?([_ | _], &1.answers))
    end

    # A caller shown one action learns of no other from the words of its
    # answers (an argument's words are main's, written for every action
    # that shares the argument).
    test "a view of one action names no other action in an answer's description" do
      tool = declared_tool()
      actions = Enum.map(tool.operations, & &1.action)

      for action <- actions do
        view = Prima.Operation.restrict(tool, [action])

        words =
          view
          |> Map.get(:output_schema)
          |> descriptions()
          |> Enum.join(" ")
          |> String.downcase()
          |> String.split(~r/[^a-z_]+/)

        assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
      end
    end

    test "each success is its declared entry", %{alice: alice, ops: ops, ctx: ctx, n: n} do
      admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)

      held = fn action, entry, args ->
        Prima.Test.Answers.assert_answer(
          Sanctum.Provider,
          "door",
          action,
          entry,
          call(admin, "door", Map.put(args, "action", action))
        )
      end

      allowed = "per_" <> Prima.Digest.sha256_hex("door-answers-#{n}")
      %{id: allow_id} = held.("allow", "entry", %{"value" => allowed, "note" => "friend"})
      %{id: deny_id} = held.("deny", "entry", %{"value" => alice})
      held.("list", "allowlist", %{})

      # The deny's removal gives the person their athanor back, and says so.
      assert %{restored: 1, note: _} =
               held.("remove", "gone", %{"id" => deny_id, "effect" => "deny"})

      held.("remove", "gone", %{"id" => allow_id, "effect" => "allow"})

      [let_in, dropped] =
        for name <- ["let-in", "dropped"] do
          identifier = "per_" <> Prima.Digest.sha256_hex("door-answers-#{name}-#{n}")

          {:error, {:door, :not_allowed}} =
            Sanctum.Door.sign_in_identifier(instance(), identifier, nil)

          identifier
        end

      %{requests: requests} = held.("requests", "asked", %{})
      asked = Map.new(requests, &{&1.value, &1.id})
      held.("resolve", "entry", %{"id" => asked[let_in], "decision" => "allow"})
      held.("resolve", "rejected", %{"id" => asked[dropped], "decision" => "reject"})
    end
  end

  defp declared_tool, do: Enum.find(Sanctum.Provider.tools(), &(&1.name == "door"))

  defp descriptions(%{} = schema),
    do:
      Enum.flat_map(schema, fn
        {"description", text} when is_binary(text) -> [text]
        {_key, value} -> descriptions(value)
      end)

  defp descriptions(list) when is_list(list), do: Enum.flat_map(list, &descriptions/1)
  defp descriptions(_value), do: []

  # Each operation declares the entry its own handler guarantees.
  describe "what each door action guarantees" do
    test "a deny answers a deny, never an allow", %{ops: ops, ctx: ctx, n: n} do
      admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
      value = "per_" <> Prima.Digest.sha256_hex("door-deny-#{n}")

      {:ok, %{effect: "deny"} = denied} =
        call(admin, "door", %{"action" => "deny", "value" => value})

      operation = door_operation("deny")
      assert Prima.Operation.answer_error(operation, "entry", denied) == nil
      assert Prima.Operation.answer_error(operation, "entry", %{denied | effect: "allow"})
      assert Prima.Operation.answer_error(operation, "entry", %{denied | kind: "wildcard"})
    end

    test "a request is an identifier asked for, never an entry written",
         %{ops: ops, ctx: ctx, n: n} do
      admin = ctx.(ops, Sanctum.TestContext.athanor_id(), platform_admin: true)
      asked = "per_" <> Prima.Digest.sha256_hex("door-asked-#{n}")
      {:error, {:door, :not_allowed}} = Sanctum.Door.sign_in_identifier(instance(), asked, nil)
      {:ok, %{requests: requests}} = call(admin, "door", %{"action" => "requests"})
      row = Enum.find(requests, &(&1.value == asked))
      operation = door_operation("requests")
      answer = %{requests: [row], count: 1}
      assert Prima.Operation.answer_error(operation, "asked", answer) == nil

      for wrong <- [
            %{row | status: "allowed"},
            %{row | kind: "wildcard"},
            %{row | effect: "deny"}
          ] do
        assert Prima.Operation.answer_error(operation, "asked", %{answer | requests: [wrong]})
      end
    end

    # A view of several actions shows one description for an argument
    # they share: main's words are written for allow and deny at once.
    test "the full door schema says a user id may be named to keep someone out", %{ops: ops} do
      admin = %{Sanctum.TestContext.local() | user_id: ops, platform_admin: true}

      {:ok, %{"tools" => tools}} =
        Emissary.MCP.Router.dispatch(admin, %Prima.MCP.Message{
          type: :request,
          id: 1,
          method: "tools/list",
          params: nil
        })

      door = Enum.find(tools, &(&1["name"] == "door"))
      assert "deny" in door["inputSchema"]["properties"]["action"]["enum"]
      assert door["inputSchema"]["properties"]["value"]["description"] =~ "usr_"
    end
  end

  defp door_operation(action) do
    {:ok, {_module, tool}} = Sanctum.Catalog.lookup("door")
    Enum.find(tool.operations, &(&1.action == action))
  end
end
