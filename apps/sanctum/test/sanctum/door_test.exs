# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.DoorTest do
  @moduledoc """
  The door judges people (`Sanctum.Door`): a person of an account, and a
  newcomer, by `*` or an allow naming their identifier, unless a deny names
  them; a refusal leaves nothing behind, and an old request admits
  nobody; the switch turned off keeps everyone with an allow of their own
  and lets nobody removed back; a
  person with no identity row names no account and stands on nothing; a
  deny naming the platform administrator is refused where it is written;
  and a store that cannot answer admits no one and denies no one.
  """

  use ExUnit.Case, async: false

  require Ecto.Query

  alias Sanctum.Door
  alias Sanctum.Door.Store
  alias Sanctum.Test.RegistryStub

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()
  defp uid(n), do: "github|https://github.com|door#{n}"
  defp identifier(n), do: "per_" <> Prima.Digest.sha256_hex("door-#{n}")

  # `fun` run while `table` cannot be read, renamed away and back in the
  # test's own transaction.
  defp unreadable(table, fun) do
    Arca.Repo.query!("ALTER TABLE #{table} RENAME TO #{table}_unavailable")
    result = fun.()
    Arca.Repo.query!("ALTER TABLE #{table}_unavailable RENAME TO #{table}")
    result
  end

  # A person with no identity row: no admission makes one, and the door
  # admits no one by it.
  defp local!(n) do
    now = DateTime.utc_now()

    {:ok, user} =
      Arca.Test.People.mint(
        Prima.Actor.system(instance()),
        %{
          id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          email: "person#{n}@example.com",
          email_verified: true,
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        }
      )

    {:ok, _athanor} = Sanctum.Provisioning.mint_personal(instance(), user)
    {:ok, person} = Sanctum.Tenancy.Users.get(instance(), user.id)
    person
  end

  # A person whose keys another CYFR holds, named here by their identifier.
  defp remote!(n) do
    now = DateTime.utc_now()

    {:ok, user} =
      Arca.Test.People.mint(
        Prima.Actor.system(instance()),
        %{
          id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          admission: "remote",
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        }
      )

    {:ok, _} =
      Arca.PersonIdentities.create(Prima.Actor.system(instance()), %{
        user_id: user.id,
        identifier: identifier(n),
        directory_url: "https://dir.example",
        head_hash: Prima.Digest.sha256("head-" <> identifier(n))
      })

    user
  end

  # The person's identity row naming their account's identifier.
  defp enrolled!(user, n) do
    now = DateTime.utc_now()

    {1, _} =
      Arca.Repo.insert_all(Arca.Schemas.PersonIdentity, [
        %{
          id: Prima.UUID7.generate_id("pid"),
          user_id: user.id,
          identifier: identifier(n),
          head_hash: Prima.Digest.sha256("head-" <> identifier(n)),
          directory_url: "https://dir.example",
          revision: 1,
          inserted_at: now,
          updated_at: now
        }
      ])

    :ok
  end

  defp session_for(user) do
    ctx =
      Sanctum.Context.build(
        instance: instance(),
        user_id: user.id,
        email: user[:email],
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

  describe "a person with no identity row" do
    test "names no account and stands on nothing: refused with no entry, under *, and by a deny" do
      alice = local!(1)
      bob = local!(2)

      assert elem({:ok, _} = Store.list(instance()), 1) == []
      assert {:error, :not_allowed} = Door.admit_person(instance(), alice)

      # `*` admits accounts, and they name none.
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      assert {:error, :not_allowed} = Door.admit_person(instance(), alice)

      # A deny naming them is the answer they are given.
      {:ok, _} = Store.deny(instance(), "person", alice.id, "ops")
      assert {:error, :denied} = Door.admit_person(instance(), alice)
      assert {:error, :not_allowed} = Door.admit_person(instance(), bob)

      # Refused at a sign-in, they leave nothing behind.
      before = elem({:ok, _} = Store.list(instance()), 1)
      assert {:error, {:door, :not_allowed}} = Door.sign_in(instance(), bob)
      assert elem({:ok, _} = Store.list(instance()), 1) == before
    end

    test "is refused by a deny of the identifier they enrolled under" do
      alice = local!(3)
      enrolled!(alice, 3)

      {:ok, _} = Store.deny(instance(), "identifier", identifier(3), "ops")
      assert {:error, :denied} = Door.admit_person(instance(), alice)
    end

    test "is never asked for an allow, and leaves nothing behind when denied" do
      alice = local!(4)
      {:ok, _} = Store.deny(instance(), "person", alice.id, "ops")
      before = elem({:ok, _} = Store.list(instance()), 1)

      assert {:error, {:door, :denied}} = Door.sign_in(instance(), alice)
      assert elem({:ok, _} = Store.list(instance()), 1) == before
    end
  end

  describe "a remote person" do
    test "is admitted by * or by an allow naming their identifier, and refused otherwise" do
      carol = remote!(10)
      assert {:error, :not_allowed} = Door.admit_person(instance(), carol)

      {:ok, _wildcard} = Store.allow(instance(), "wildcard", "*", "ops")
      assert {:ok, :allowed} = Door.admit_person(instance(), carol)
      assert {:error, :not_allowed} = Door.admit_person(instance(), local!(9))

      {:ok, _} = Store.allow(instance(), "identifier", identifier(11), "ops")
      assert {:ok, :allowed} = Door.admit_person(instance(), remote!(11))
    end

    test "a deny of the person or of the identifier wins over * and over the allow" do
      carol = remote!(12)
      dave = remote!(13)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      {:ok, _} = Store.allow(instance(), "identifier", identifier(13), "ops")

      {:ok, _} = Store.deny(instance(), "person", carol.id, "ops")
      {:ok, _} = Store.deny(instance(), "identifier", identifier(13), "ops")

      assert {:error, :denied} = Door.admit_person(instance(), carol)
      assert {:error, :denied} = Door.admit_person(instance(), dave)
    end

    test "an unadmitted one is refused and leaves nothing behind: nobody asks at the door" do
      carol = remote!(14)
      {:ok, carol} = Sanctum.Tenancy.Users.set_namespace(instance(), carol, "carol")

      assert {:error, {:door, :not_allowed}} = Door.sign_in(instance(), carol)
      assert {:error, {:door, :not_allowed}} = Door.sign_in(instance(), carol)
      assert elem({:ok, _} = Store.list(instance()), 1) == []
    end

    test "an old request admits nobody, and is no allow waiting" do
      carol = remote!(17)
      now = DateTime.utc_now()

      # One for Carol, who is here, and one for an account nobody here holds.
      {2, _} =
        Arca.Repo.insert_all(
          Arca.Schemas.ServerAllowlistEntry,
          for n <- [17, 18] do
            %{
              id: Prima.UUID7.generate_id("door"),
              kind: "identifier",
              value: identifier(n),
              effect: "allow",
              status: "requested",
              requested_by: identifier(n),
              created_at: now,
              updated_at: now
            }
          end
        )

      assert {:error, :not_allowed} = Door.admit_person(instance(), carol)
      assert {:ok, []} = Store.waiting(instance())
    end

    test "a denied one gets no request, and an admitted one writes nothing" do
      carol = remote!(15)
      dave = remote!(16)
      {:ok, _} = Store.deny(instance(), "identifier", identifier(15), "ops")
      {:ok, _} = Store.allow(instance(), "identifier", identifier(16), "ops")
      before = elem({:ok, _} = Store.list(instance()), 1)

      assert {:error, {:door, :denied}} = Door.sign_in(instance(), carol)
      assert {:ok, :allowed} = Door.sign_in(instance(), dave)
      assert elem({:ok, _} = Store.list(instance()), 1) == before
    end
  end

  describe "a person's standing" do
    test "a denial marked on the person refuses them while the allow of their account stands, " <>
           "and allowing them again admits them" do
      {:ok, person} = Sanctum.Test.People.linked(%{id: "github|https://github.com|door-standing"})
      Sanctum.Test.People.admit!(person)
      assert {:ok, :allowed} = Door.admit_person(instance(), person)

      {:ok, denied} = Sanctum.Tenancy.Users.deny(instance(), person)
      assert [%{kind: "identifier", effect: "allow"}] = elem({:ok, _} = Store.list(instance()), 1)
      assert {:error, :not_allowed} = Door.admit_person(instance(), person)

      {:ok, _allowed} = Sanctum.Tenancy.Users.allow(instance(), denied)
      assert {:ok, :allowed} = Door.admit_person(instance(), person)
    end
  end

  describe "an invitation's allow" do
    test "admits a later sign-in of the remote person, with no invitation" do
      carol = remote!(40)
      assert {:error, :not_allowed} = Door.admit_person(instance(), carol)

      assert {:ok, %{effect: "allow", status: "allowed", note: "invitation inv_40"}} =
               Store.allow_unless_denied(instance(), "identifier", identifier(40), "usr_issuer",
                 note: "invitation inv_40"
               )

      assert {:ok, :allowed} = Door.admit_person(instance(), carol)
      assert {:ok, :allowed} = Door.sign_in(instance(), carol)
      assert {:ok, :allowed} = Door.admit_identifier(instance(), identifier(40))
    end

    test "is outranked by a deny written after it, of the person or of the identifier" do
      carol = remote!(41)
      dave = remote!(42)
      {:ok, _} = Store.allow_unless_denied(instance(), "identifier", identifier(41), "usr_issuer")
      {:ok, _} = Store.allow_unless_denied(instance(), "identifier", identifier(42), "usr_issuer")

      {:ok, _} = Store.deny(instance(), "person", carol.id, "ops")
      {:ok, %{effect: "deny"}} = Store.deny(instance(), "identifier", identifier(42), "ops")

      assert {:error, {:door, :denied}} = Door.sign_in(instance(), carol)
      assert {:error, {:door, :denied}} = Door.sign_in(instance(), dave)
    end

    test "over a deny leaves the deny and answers denied" do
      dave = remote!(43)
      {:ok, deny} = Store.deny(instance(), "identifier", identifier(43), "ops", note: "no")

      assert {:error, :denied} =
               Store.allow_unless_denied(instance(), "identifier", identifier(43), "usr_issuer",
                 note: "invitation inv_43"
               )

      assert [^deny] =
               Enum.filter(
                 elem({:ok, _} = Store.list(instance()), 1),
                 &(&1.value == identifier(43))
               )

      assert {:error, :denied} = Door.admit_person(instance(), dave)
    end
  end

  describe "a remote newcomer" do
    test "is admitted by * or an allow of their identifier, and a refusal leaves nothing behind" do
      assert {:error, {:door, :not_allowed}} = Door.sign_in_identifier(instance(), identifier(20))
      assert elem({:ok, _} = Store.list(instance()), 1) == []
      assert {:error, :not_allowed} = Door.admit_identifier(instance(), identifier(20))

      {:ok, _} = Store.allow(instance(), "identifier", identifier(21), "ops")
      assert {:ok, :allowed} = Door.sign_in_identifier(instance(), identifier(21))
      assert {:ok, :allowed} = Door.admit_identifier(instance(), identifier(21))

      {:ok, _} = Store.deny(instance(), "identifier", identifier(22), "ops")
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      assert {:ok, :allowed} = Door.admit_identifier(instance(), identifier(20))
      assert {:error, {:door, :denied}} = Door.sign_in_identifier(instance(), identifier(22))
    end
  end

  describe "the switch" do
    # How many times `fun` tells the open People pages, from this process.
    defp people_told(fun) do
      test = self()
      handler = "door-people-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:cyfr, :sanctum, :notify],
          fn _event, _measurements, %{kind: kind}, _ ->
            if self() == test and kind == :people_changed, do: send(test, :people_told)
          end,
          nil
        )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      count_told(0)
    end

    defp count_told(n) do
      receive do
        :people_told -> count_told(n + 1)
      after
        0 -> n
      end
    end

    # Someone the switch let in, back by a sign-in: their own allow is
    # written, and every open People page, which lists by it, is told
    # once; again, with nothing written, nobody is.
    test "an allow written as someone comes back is told to the open People pages, once" do
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      zed = remote!(58)
      {:ok, here} = Store.here(instance())
      refute Enum.any?(here, &(&1.user_id == zed.id))

      assert people_told(fn -> assert :ok = Store.came_in(instance(), zed.id) end) == 1
      {:ok, here} = Store.here(instance())
      assert Enum.any?(here, &(&1.user_id == zed.id))

      assert people_told(fn -> assert :ok = Store.came_in(instance(), zed.id) end) == 0
    end

    # Who stays is who holds an allow of their own: the switch going off
    # writes nothing, so someone `*` alone let in is out.
    test "turned off writes nothing: who holds an allow of their own stays, and someone * " <>
           "alone let in is out; it is never removed as an entry" do
      dave = remote!(51)
      {:ok, _} = Store.allow(instance(), "identifier", identifier(51), "ops", label: "dave")
      erin = remote!(52)
      {:ok, _} = Store.deny(instance(), "person", erin.id, "ops")
      {:ok, wildcard} = Store.allow(instance(), "wildcard", "*", "ops")
      carol = remote!(50)

      assert {:error, :switch} = Store.remove(instance(), wildcard.id, "allow")
      assert {:ok, true} = Store.wildcard(instance())
      assert {:ok, :allowed} = Door.admit_person(instance(), carol)
      {:ok, before} = Store.list(instance())

      assert :ok = Store.switch_off(instance())
      assert {:ok, false} = Store.wildcard(instance())
      assert {:ok, :allowed} = Door.admit_person(instance(), dave)
      assert {:error, :not_allowed} = Door.admit_person(instance(), carol)
      assert {:error, :denied} = Door.admit_person(instance(), erin)
      assert {:ok, after_off} = Store.list(instance())

      assert Enum.sort(Enum.map(after_off, & &1.id)) ==
               Enum.sort(Enum.map(before -- [wildcard], & &1.id))

      assert {:error, :not_found} = Store.switch_off(instance())
    end

    # Removed while it was off, then the switch on and off again: never
    # come back, they are not let in again.
    test "turned off gives nobody removed their place back" do
      chk = remote!(53)
      {:ok, allow} = Store.allow(instance(), "identifier", identifier(53), "ops", label: "chk")
      {:ok, _} = Store.remove(instance(), allow.id, "allow", %{open: false})
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      assert {:ok, :allowed} = Door.admit_person(instance(), chk)

      assert :ok = Store.switch_off(instance())
      assert {:error, :not_allowed} = Door.admit_person(instance(), chk)
      assert {:ok, entries} = Store.list(instance())
      refute Enum.any?(entries, &(&1.value == identifier(53)))
    end

    # Two people with the same history, each with their own allow removed
    # (by the tool) while the switch is on, one made before it went on and
    # one after: both are out when it goes off, whenever they were made.
    test "turned off puts out everyone whose own allow was removed while it was on, " <>
           "whenever they were made" do
      ann = remote!(56)
      {:ok, _} = Store.allow(instance(), "identifier", identifier(56), "ops", label: "ann")
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      bob = remote!(57)
      {:ok, _} = Store.allow(instance(), "identifier", identifier(57), "ops", label: "bob")
      {:ok, entries} = Store.list(instance())

      for %{effect: "allow", value: value, id: id} <- entries,
          value in [identifier(56), identifier(57)] do
        {:ok, _} = Store.remove(instance(), id, "allow")
      end

      assert {:ok, :allowed} = Door.admit_person(instance(), ann)
      assert {:ok, :allowed} = Door.admit_person(instance(), bob)

      assert :ok = Store.switch_off(instance())
      assert {:error, :not_allowed} = Door.admit_person(instance(), ann)
      assert {:error, :not_allowed} = Door.admit_person(instance(), bob)
      assert {:ok, entries} = Store.list(instance())
      refute Enum.any?(entries, &(&1.value in [identifier(56), identifier(57)]))
    end

    test "the people here are read with their own allow, and an allow whose person never " <>
           "came waits" do
      carol = remote!(53)
      {:ok, own} = Store.allow(instance(), "identifier", identifier(53), "ops")
      dave = remote!(54)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      {:ok, waiting} = Store.allow(instance(), "identifier", identifier(55), "ops", label: "fay")

      {:ok, here} = Store.here(instance())
      assert %{allow: own_id, admin: false} = Enum.find(here, &(&1.user_id == carol.id))
      assert own_id == own.id
      # Dave stands on `*` alone, his own allow gone: admitted while the
      # switch is on, but not among the people here, whom it going off keeps.
      assert {:ok, :allowed} = Door.admit_person(instance(), dave)
      refute Enum.any?(here, &(&1.user_id == dave.id))
      assert {:ok, [%{id: waiting_id, label: "fay"}]} = Store.waiting(instance())
      assert waiting_id == waiting.id
    end
  end

  describe "the entries" do
    test "an allow names an identifier or *, a deny a person or an identifier" do
      alice = local!(30)

      for {verb, kind, value} <- [
            {:allow, "person", alice.id},
            {:deny, "wildcard", "*"},
            {:allow, "email", "a@example.com"},
            {:deny, "user_id", uid(30)}
          ] do
        assert_raise FunctionClauseError, fn ->
          apply(Store, verb, [instance(), kind, value, "ops"])
        end
      end

      assert elem({:ok, _} = Store.list(instance()), 1) == []
    end

    test "a deny naming the platform administrator is refused, by person or by identifier" do
      operator = local!(31)
      enrolled!(operator, 31)
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)
      # The allow setup writes for its account.
      {:ok, _} = Store.allow(instance(), "identifier", identifier(31), "setup")

      assert {:error, :platform_admin} = Store.deny(instance(), "person", operator.id, "ops")

      assert {:error, :platform_admin} =
               Store.deny(instance(), "identifier", identifier(31), "ops")

      assert [%{effect: "allow"}] = elem({:ok, _} = Store.list(instance()), 1)
      assert {:ok, :allowed} = Door.admit_person(instance(), operator)
    end

    test "the platform administrator's allow is never removed; anyone else's is" do
      operator = local!(36)
      enrolled!(operator, 36)
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)
      {:ok, own} = Store.allow(instance(), "identifier", identifier(36), "setup")
      {:ok, other} = Store.allow(instance(), "identifier", identifier(37), "ops")

      assert {:error, :platform_admin} = Store.remove(instance(), own.id, "allow")
      assert {:ok, :allowed} = Door.admit_person(instance(), operator)

      assert {:ok, _} = Store.remove(instance(), other.id, "allow")
      assert [%{id: id}] = elem({:ok, _} = Store.list(instance()), 1)
      assert id == own.id
    end

    @tag :capture_log
    test "a guard that cannot read the person refuses, removing nothing and writing no deny" do
      operator = local!(39)
      enrolled!(operator, 39)
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)
      {:ok, own} = Store.allow(instance(), "identifier", identifier(39), "setup")

      # The identity row unreadable, then the person's row: neither tells
      # whether the entry names the administrator.
      for table <- ~w(person_identities users) do
        assert {:error, :unavailable} =
                 unreadable(table, fn -> Store.remove(instance(), own.id, "allow") end)

        assert {:error, :unavailable} =
                 unreadable(table, fn ->
                   Store.deny(instance(), "identifier", identifier(39), "ops")
                 end)

        assert [%{id: id, effect: "allow"}] = elem({:ok, _} = Store.list(instance()), 1)
        assert id == own.id
      end

      # A block by the person's id that cannot read their account writes
      # nothing either, rather than a deny that leaves their allow.
      for table <- ~w(person_identities users) do
        assert {:error, :unavailable} =
                 unreadable(table, fn -> Store.deny(instance(), "person", operator.id, "ops") end)

        assert [%{effect: "allow"}] = elem({:ok, _} = Store.list(instance()), 1)
      end
    end

    @tag :capture_log
    test "an older door's deny of a person goes with the allow it left, or not at all" do
      carol = remote!(70)
      {:ok, allow} = Store.allow(instance(), "identifier", identifier(70), "ops")

      {:ok, deny} =
        Arca.Doors.insert(Prima.Actor.system(instance()), %{
          kind: "person",
          value: carol.id,
          effect: "deny"
        })

      # The account unread, whether an allow stands beside it is not known.
      assert {:error, :unavailable} =
               unreadable("person_identities", fn -> Store.remove(instance(), deny.id, "deny") end)

      assert {:ok, [_, _]} = Store.list(instance())
      assert {:error, :denied} = Door.admit_person(instance(), carol)

      assert {:ok, %{id: id}} = Store.remove(instance(), deny.id, "deny")
      assert id == deny.id
      assert {:error, :not_found} = Store.get(instance(), allow.id)
      assert {:error, :not_allowed} = Door.admit_person(instance(), carol)
    end

    test "an older door's deny beside an administrator's allow leaves that allow" do
      operator = remote!(71)
      {:ok, _} = Store.allow(instance(), "identifier", identifier(71), "setup")
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)

      {:ok, deny} =
        Arca.Doors.insert(Prima.Actor.system(instance()), %{
          kind: "person",
          value: operator.id,
          effect: "deny"
        })

      assert {:ok, _} = Store.remove(instance(), deny.id, "deny")
      assert {:ok, :allowed} = Door.admit_person(instance(), operator)
    end

    # No admission makes a person with no account; an id typed by hand can
    # name nobody at all.
    test "a deny of an id that names no account keeps the id, and its removal lets nobody in" do
      alice = local!(72)
      nobody = Prima.UUID7.generate_id(Prima.PersonId.prefix())
      ctx = Sanctum.TestContext.local() |> Map.put(:platform_admin, true)

      for id <- [alice.id, nobody] do
        assert {:ok, %{kind: "person", value: ^id, id: deny}} =
                 Sanctum.Provider.handle("door", ctx, %{"action" => "deny", "value" => id})

        assert {:ok, %{standing: "not_allowed"}} =
                 Sanctum.Provider.handle("door", ctx, %{
                   "action" => "remove",
                   "id" => deny,
                   "effect" => "deny"
                 })

        assert {:error, :not_allowed} = Door.admit_person(instance(), %{id: id})
      end

      assert {:ok, []} = Store.list(instance())
    end

    @tag :capture_log
    test "an unblock whose people cannot be read stands and says none was restored" do
      denied = remote!(40)
      {:ok, deny} = Store.deny(instance(), "identifier", identifier(40), "ops")
      {:ok, _} = Sanctum.Tenancy.Users.deny(instance(), denied)
      ctx = Sanctum.TestContext.local() |> Map.put(:platform_admin, true)

      assert {:error, %Prima.Refusal{message: message}} =
               unreadable("person_identities", fn ->
                 Sanctum.Providers.Door.handle(ctx, %{
                   "action" => "remove",
                   "id" => deny.id,
                   "effect" => "deny"
                 })
               end)

      assert message =~ "The entry is removed, but the people it names could not be read"
      assert {:ok, false} = Store.denied(instance(), nil, identifier(40))
      assert {:ok, %{status: "denied"}} = Sanctum.Tenancy.Users.get(instance(), denied.id)
    end

    test "concurrent allows for one identifier leave one row, and nobody sees a conflict" do
      allows =
        1..4
        |> Task.async_stream(
          fn _ -> Store.allow(instance(), "identifier", identifier(33), "ops") end,
          max_concurrency: 4,
          timeout: 10_000
        )
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(allows, &match?({:ok, %{status: "allowed"}}, &1))
      entries = elem({:ok, _} = Store.list(instance()), 1)
      assert Enum.count(entries, &(&1.value == identifier(33))) == 1
    end

    test "a deny row is honoured whatever its status column says" do
      carol = remote!(34)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")
      {:ok, deny} = Store.deny(instance(), "identifier", identifier(34), "ops")

      {1, _} =
        Arca.Repo.update_all(
          Ecto.Query.from(e in Arca.Schemas.ServerAllowlistEntry, where: e.id == ^deny.id),
          set: [status: "requested"]
        )

      assert {:error, :denied} = Door.admit_person(instance(), carol)
    end
  end

  describe "a removal asked about what it showed" do
    defp remove(args) do
      operator =
        Sanctum.Context.build(
          instance: instance(),
          user_id: "usr_operator",
          authenticated: true,
          via: :screen
        )

      Sanctum.Provider.handle("door", operator, Map.put(args, "action", "remove"))
    end

    # Each refusal says what is so now, true for every caller that sent
    # what it was shown: a Remove, a Cancel, an Unblock.
    test "is refused, removing nothing, saying what is so now" do
      waiting = identifier(60)
      {:ok, allow} = Store.allow(instance(), "identifier", waiting, "ops")
      {:ok, deny} = Store.deny(instance(), "identifier", identifier(61), "ops")

      for {args, sentence} <- [
            {%{"id" => allow.id, "effect" => "allow", "resolved" => "here"},
             "Whom this entry names has left since you were asked, so nothing was removed"},
            {%{"id" => deny.id, "effect" => "deny", "resolved" => "here"},
             "Whom this entry names has left since you were asked, so nothing was removed"},
            {%{"id" => allow.id, "effect" => "allow", "open" => true},
             "Only people with an invitation can join now, which was not so when you were " <>
               "asked, so nothing was removed"}
          ] do
        assert {:error, {:conflict, ^sentence}} = remove(args)
      end

      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")

      assert {:error, {:conflict, sentence}} =
               remove(%{"id" => allow.id, "effect" => "allow", "open" => false})

      assert sentence ==
               "Anyone with this CYFR's link can join now, which they could not when you were " <>
                 "asked, so nothing was removed"

      assert {:ok, %{effect: "allow"}} = Store.get(instance(), allow.id)
      assert {:ok, %{effect: "deny"}} = Store.get(instance(), deny.id)
    end

    # A read the store did not answer is no change: nothing is removed, and
    # the answer says CYFR could not check.
    #
    # The standing column only the admission read names: the entry and the
    # mark are still read, and only whether the person is in is not.
    test "is refused, removing nothing, where what it showed could not be read" do
      remote!(62)
      {:ok, allow} = Store.allow(instance(), "identifier", identifier(62), "ops")
      Arca.Repo.query!("ALTER TABLE users RENAME COLUMN status TO status_unavailable")

      answer =
        try do
          ExUnit.CaptureLog.capture_log(fn ->
            send(
              self(),
              {:answer, remove(%{"id" => allow.id, "effect" => "allow", "resolved" => "here"})}
            )
          end)

          receive do: ({:answer, answer} -> answer)
        after
          Arca.Repo.query!("ALTER TABLE users RENAME COLUMN status_unavailable TO status")
        end

      assert {:error, %{class: :unavailable, message: message}} = answer
      assert message =~ "CYFR could not check whether that changed since you were asked"
      assert {:ok, %{effect: "allow"}} = Store.get(instance(), allow.id)
    end
  end

  describe "an entry made from a handle" do
    # A handle's answer is read at the directory it names: a scripted one.
    setup do
      tls = Sanctum.Test.DirectoryServer.tls()
      Sanctum.Test.DirectoryServer.listen!()
      Sanctum.Test.DirectoryServer.seam!(tls)
      %{directory: Sanctum.Test.DirectoryServer.start!(tls)}
    end

    # An account at the scripted directory, held by no person here.
    defp account_at!(directory),
      do: Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url).identifier

    # The person `remote_at!/2` makes, and the identifier of their account.
    defp held_at!(directory, n) do
      user = remote_at!(directory, n)
      {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance(), user.id)
      {user, identifier}
    end

    defp door(action, value, note \\ nil) do
      operator =
        Sanctum.Context.build(
          instance: instance(),
          user_id: "usr_operator",
          authenticated: true,
          via: :screen
        )

      args = %{"action" => action, "value" => value}
      args = if note, do: Map.put(args, "note", note), else: args
      Sanctum.Provider.handle("door", operator, args)
    end

    test "a handle reassigned after a deny was made from it moves no block", %{
      directory: directory
    } do
      {first, a} = held_at!(directory, 40)
      {second, b} = held_at!(directory, 41)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")

      RegistryStub.handles!(%{"alice" => a}, directory.url)
      assert {:ok, denied} = door("deny", "@alice")
      assert %{kind: "identifier", label: "alice"} = denied
      assert denied.value == a

      # The registry gives the handle to someone else.
      RegistryStub.handles!(%{"alice" => b}, directory.url)
      assert {:ok, b} == Sanctum.Handle.identifier(instance(), "alice")

      assert [%{kind: "identifier", effect: "deny", label: "alice"} = entry] =
               for(%{effect: "deny"} = e <- elem({:ok, _} = Store.list(instance()), 1), do: e)

      assert entry.value == a
      assert {:error, :denied} = Door.admit_person(instance(), first)
      assert {:ok, :allowed} = Door.admit_person(instance(), second)
    end

    test "a deny by handle writes the identifier the handle names, and a platform administrator's is refused",
         %{directory: directory} do
      {carol, c} = held_at!(directory, 42)
      {operator, o} = held_at!(directory, 43)
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)
      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")

      RegistryStub.handles!(%{"carol" => c, "ops" => o}, directory.url)
      assert {:ok, %{effect: "deny", label: "carol", ejected: 0}} = door("deny", "@carol")
      assert {:error, :denied} = Door.admit_person(instance(), carol)

      assert {:error, {:invalid_argument, _}} = door("deny", "@ops")

      refute Enum.any?(
               elem({:ok, _} = Store.list(instance()), 1),
               &(&1.value == o and &1.effect == "deny")
             )
    end

    test "each write states the label anew: another handle relabels, the identifier clears it",
         %{directory: directory} do
      x = account_at!(directory)
      {:ok, entry} = Store.allow(instance(), "identifier", x, "ops", label: "alice")
      assert entry.label == "alice"

      {:ok, entry} = Store.deny(instance(), "identifier", x, "ops", label: "alicia")
      assert %{effect: "deny", label: "alicia"} = entry

      {:ok, entry} = Store.allow(instance(), "identifier", x, "ops", note: "back")
      assert %{effect: "allow", label: nil, note: "back"} = entry
      assert [%{label: nil}] = elem({:ok, _} = Store.list(instance()), 1)

      # Only an identifier entry is made from a handle, spelled as one.
      assert {:error, {:invalid, %{label: _}}} =
               Store.allow(instance(), "wildcard", "*", "ops", label: "alice")

      assert {:error, {:invalid, %{label: _}}} =
               Store.allow(instance(), "identifier", identifier(45), "ops", label: "Not A Handle")

      # Through the operation: by handle, then by the identifier itself.
      RegistryStub.handles!(%{"alice" => x}, directory.url)
      assert {:ok, %{label: "alice"}} = door("deny", "@alice")
      assert {:ok, shown} = door("deny", x)
      refute Map.has_key?(shown, :label)
    end

    test "a deny by handle of someone never here takes back the invitations open for that " <>
           "@name, and says so; another name's stays",
         %{directory: directory} do
      {operator, _o} = held_at!(directory, 46)
      {:ok, _} = Sanctum.TestContext.ensure_platform(operator.id)
      admin = Sanctum.TestContext.session!(operator.id) |> Map.put(:platform_admin, true)
      x = account_at!(directory)
      RegistryStub.handles!(%{"alice" => x}, directory.url)

      invite = fn name ->
        {:ok, %{invitation: invitation}} = Sanctum.Invitations.create(admin, nil, name)
        invitation.id
      end

      [first, second, other] = [invite.("alice"), invite.("alice"), invite.("bob")]
      revoked = fn id -> Arca.Repo.get!(Arca.Schemas.Invitation, id).revoked_at end

      assert {:ok, %{message: message}} = door("deny", "@alice")

      assert message ==
               "Sign-in is denied: 0 people signed out, and the 2 invitations for @alice taken back."

      assert %DateTime{} = revoked.(first)
      assert %DateTime{} = revoked.(second)
      assert revoked.(other) == nil

      # A deny with none open says nothing more.
      assert {:ok, %{message: "Sign-in is denied: 0 people signed out."}} = door("deny", "@alice")
    end

    test "with the registry down, or a handle no one holds, nothing is written" do
      RegistryStub.handles!(%{"alice" => :close})

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :registry_unavailable} = door("deny", "@alice")
      end)

      RegistryStub.handles!(%{})
      assert {:error, :handle_not_found} = door("deny", "@nobody")

      assert elem({:ok, _} = Store.list(instance()), 1) == []
    end

    test "a misspelled handle is an invalid argument, and the registry is not asked" do
      RegistryStub.start!(fn _ -> flunk("no request is sent") end)

      for value <- ["@Alice", "@", "@a/b", "@-alice"] do
        assert {:error, {:invalid_argument, sentence}} = door("deny", value)
        assert sentence =~ "neither a name nor a person's id"
      end

      refute_received {:registry_request, _}
      assert elem({:ok, _} = Store.list(instance()), 1) == []
    end

    test "the resolution writes nothing: no entry exists until the write", %{
      directory: directory
    } do
      x = account_at!(directory)
      RegistryStub.handles!(%{"alice" => x}, directory.url)

      assert {:ok, x} == Sanctum.Handle.identifier(instance(), "alice")
      assert_received {:registry_request, %{path: "/v1/handles/alice"}}
      assert elem({:ok, _} = Store.list(instance()), 1) == []
      assert {:error, :not_allowed} = Door.admit_identifier(instance(), x)

      assert {:ok, _} = door("deny", "@alice")

      assert [%{label: "alice", effect: "deny"} = entry] =
               elem({:ok, _} = Store.list(instance()), 1)

      assert entry.value == x
    end
  end

  describe "reconcile/0 — the door outlives nothing" do
    # A remote person's session records their head, read fresh from their
    # directory: a scripted one here.
    setup do
      tls = Sanctum.Test.DirectoryServer.tls()
      Sanctum.Test.DirectoryServer.listen!()
      Sanctum.Test.DirectoryServer.seam!(tls)
      %{directory: Sanctum.Test.DirectoryServer.start!(tls)}
    end

    defp remote_at!(directory, n) do
      user = local!(n)
      account = Sanctum.Test.DirectoryServer.account!(directory.dir, directory.url)
      :ok = Sanctum.Test.DirectoryServer.account_person!(user.id, account)
      user
    end

    test "a removed allow ejects the person it alone admitted, and never one another allow admits",
         %{directory: directory} do
      stranger = remote_at!(directory, 40)
      local = remote_at!(directory, 41)
      {:ok, stranger_id} = Sanctum.Tenancy.Users.identifier(instance(), stranger.id)
      {:ok, theirs} = Store.allow(instance(), "identifier", stranger_id, "ops")
      {:ok, identifier} = Sanctum.Tenancy.Users.identifier(instance(), local.id)
      {:ok, _} = Store.allow(instance(), "identifier", identifier, "ops")

      stranger_session = session_for(stranger)
      local_session = session_for(local)

      {:ok, _} = Store.remove(instance(), theirs.id, "allow")

      # The door is re-asked about everyone, rather than guess which entry
      # admitted whom.
      assert {:ok, %{signed_out: 1, failed: []}} = Door.reconcile(instance())

      assert {:error, :invalid_session} =
               Sanctum.Session.load(instance(), stranger_session.token, :screen)

      assert {:ok, _} = Sanctum.Session.load(instance(), local_session.token, :screen)
    end

    test "ejecting is not denying: standing survives", %{directory: directory} do
      stranger = remote_at!(directory, 42)
      {:ok, stranger_id} = Sanctum.Tenancy.Users.identifier(instance(), stranger.id)
      {:ok, theirs} = Store.allow(instance(), "identifier", stranger_id, "ops")
      session = session_for(stranger)

      {:ok, _} = Store.remove(instance(), theirs.id, "allow")
      assert {:ok, %{signed_out: 1, failed: []}} = Door.reconcile(instance())
      assert {:error, :invalid_session} = Sanctum.Session.load(instance(), session.token, :screen)

      {:ok, after_eject} = Sanctum.Tenancy.Users.get(instance(), stranger.id)
      assert after_eject.status == "active"
      assert after_eject.denied_at == nil
    end
  end

  describe "reconcile/0 — past the first page" do
    # More people than one page, with a refused person on the second: a
    # sign-in that moves them up the recency order while the walk reads the
    # first page must not let them through the walk.
    test "a refused person whose last sign-in moves between pages is still ejected" do
      now = DateTime.utc_now()

      people =
        for i <- 1..600 do
          seen = DateTime.add(now, -i, :second)

          %{
            id: "door-page-#{String.pad_leading(Integer.to_string(i), 4, "0")}",
            email: "page#{i}@example.com",
            email_verified: true,
            admission: "open",
            status: "active",
            security_generation: 1,
            first_seen_at: seen,
            last_seen_at: seen,
            created_at: seen,
            updated_at: seen
          }
        end

      {600, _} = Arca.Repo.insert_all(Arca.Schemas.User, people)

      # Each a person of an account, whom `*` admits.
      {600, _} =
        Arca.Repo.insert_all(
          Arca.Schemas.PersonIdentity,
          for %{id: user_id} <- people do
            account = "per_" <> Prima.Digest.sha256_hex(user_id)

            %{
              id: Prima.UUID7.generate_id("pid"),
              user_id: user_id,
              identifier: account,
              head_hash: Prima.Digest.sha256("head-" <> account),
              directory_url: "https://dir.example",
              revision: 1,
              inserted_at: now,
              updated_at: now
            }
          end
        )

      {:ok, _} = Store.allow(instance(), "wildcard", "*", "ops")

      refused = local!(50)
      session = session_for(refused)
      tenant = Sanctum.TestContext.local()
      own = Sanctum.Test.People.athanor!(refused)

      {:ok, key} =
        Sanctum.TestContext.create_key(
          %{tenant | user_id: refused.id, athanor_id: own.id},
          %{name: "late"}
        )

      {:ok, _} = Store.deny(instance(), "person", refused.id, "ops")

      # Seen longest ago, so the most recently seen first puts them on the
      # second page; their id sorts after every filler's, so id order does.
      set_last_seen!(refused.id, DateTime.add(now, -86_400, :second))

      test = self()
      handler = "door-page-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:arca, :repo, :query],
          &__MODULE__.sign_in_after_first_page/4,
          %{test: test, user_id: refused.id, at: DateTime.add(now, 3_600, :second)}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:ok, %{signed_out: 1, failed: []}} = Door.reconcile(instance())
      assert_received :signed_in_between_pages

      assert {:error, :invalid_session} = Sanctum.Session.load(instance(), session.token, :screen)
      assert {:error, _} = Sanctum.ApiKey.validate(instance(), key.api_key)
    end
  end

  # The refused person signs in once the walk's first page of people has
  # been read in the walking process: their last sign-in moves to now.
  @doc false
  def sign_in_after_first_page(_event, _measurements, %{source: "users", query: query}, config) do
    if self() == config.test and query =~ "LIMIT" and not Process.get(:signed_in?, false) do
      Process.put(:signed_in?, true)
      set_last_seen!(config.user_id, config.at)
      send(config.test, :signed_in_between_pages)
    end
  end

  def sign_in_after_first_page(_event, _measurements, _metadata, _config), do: :ok

  defp set_last_seen!(user_id, at) do
    {1, _} =
      Arca.Repo.update_all(
        Ecto.Query.from(u in Arca.Schemas.User, where: u.id == ^user_id),
        set: [last_seen_at: at]
      )

    :ok
  end

  describe "a door that cannot be read" do
    # Absent data, denied access and unavailable infrastructure are three
    # answers, and the door is where the difference decides who gets in.
    # Dropping the table inside the sandbox transaction is the one way to
    # make the store fail the way it would in an outage.
    defp drop_door do
      Arca.Repo.query!("DROP TABLE server_allowlist")
    end

    test "refuses a person as :unavailable — not as :denied, and not as :not_allowed" do
      alice = local!(60)
      drop_door()

      assert {:error, :unavailable} = Door.admit_person(instance(), alice)
    end

    test "a sign-in's refusal carries :unavailable" do
      carol = remote!(61)
      handler = "door-outage-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler,
        [:cyfr, :sanctum, :door, :refused],
        fn _e, _m, meta, _c -> send(parent, {:refused, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      drop_door()

      assert {:error, {:door, :unavailable}} = Door.sign_in(instance(), carol)

      assert_receive {:refused, %{reason: :unavailable}}
    end

    test "an identifier is not admitted through an unreadable door" do
      drop_door()

      assert {:error, :unavailable} = Door.admit_identifier(instance(), identifier(62))
    end

    test "reconcile ejects nobody it could not ask about" do
      local!(63)
      drop_door()

      # The walk reads the users rows first and the door per person, so the
      # refusal it sees is `:unavailable` — which is not a refusal. Ejecting
      # on it would take every session and key on the server the first time
      # the store blinked.
      assert {:ok, %{signed_out: 0, failed: []}} = Door.reconcile(instance())
    end
  end
end
