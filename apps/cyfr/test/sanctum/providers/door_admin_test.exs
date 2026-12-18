# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.DoorAdminTest do
  @moduledoc """
  `door.mark_admin` and `door.clear_admin`: a platform administrator makes
  another person of this CYFR an administrator, writing their account's
  allow, and takes the mark away, each only under a fresh confirmation
  naming the person; the last mark is never taken away, and a denied
  person is never marked.
  """
  use ExUnit.Case, async: false

  alias Sanctum.Providers.Door
  alias Sanctum.Tenancy
  alias Sanctum.Tenancy.Users

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    Prima.Test.RateLimiter.reset!()
    on_exit(&Prima.Test.RateLimiter.reset!/0)

    n = System.unique_integer([:positive])

    [ops, mira] =
      for name <- ["ops", "mira"] do
        {:ok, user} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|#{name}-#{n}",
            provider: "github",
            email: "#{name}#{n}@example.com",
            verified: true
          })

        user
      end

    {:ok, _} = Tenancy.Users.set_namespace(instance(), mira, "mira-#{n}")
    # Mira is in this CYFR, as a person the People page offers the mark.
    Sanctum.Test.People.admit!(mira.id)
    {:ok, _} = Sanctum.TestContext.ensure_platform(ops.id)
    admin = Sanctum.TestContext.session!(ops.id) |> Map.put(:platform_admin, true)
    %{ops: ops, mira: mira, admin: admin, n: n}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp door(ctx, action, person),
    do: Door.handle(ctx, %{"action" => action, "person" => person})

  test "both are the platform administrator's, and taking the mark away reduces authority" do
    %{operations: operations} = Door.definition()

    for action <- ["mark_admin", "clear_admin"] do
      operation = Enum.find(operations, &(&1.action == action))
      assert operation.scope == :platform, action
      assert [%{name: "person", required: true}] = operation.args
    end

    assert Enum.find(operations, &(&1.action == "clear_admin")).reduces_authority
  end

  test "taking the mark away names the person it acts on and says they keep their account" do
    %{operations: operations} = Door.definition()
    clear = Enum.find(operations, &(&1.action == "clear_admin"))

    # The command line asks for the person typed before it calls.
    assert clear.destroys == "person"
    assert clear.words.sentence =~ "keep their account"
  end

  test "marking asks a fresh confirmation and changes nothing without it", %{
    admin: admin,
    mira: mira
  } do
    assert {:error, {:confirmation_required, %{operation: "door.mark_admin"}}} =
             door(admin, "mark_admin", mira.id)

    refute Tenancy.platform_admin?(instance(), mira.id)
  end

  test "the confirmation names the person by their name here, never by their id",
       %{admin: admin, mira: mira, n: n} do
    for action <- ["mark_admin", "clear_admin"] do
      assert {:error, {:confirmation_required, %{id: secret}}} = door(admin, action, mira.id)

      {:ok, record} =
        Arca.PendingConfirmations.get(
          Sanctum.Context.actor(admin),
          Prima.Confirmation.ref(secret)
        )

      preview = Jason.decode!(record.preview)
      assert preview["resource"] == "@mira-#{n}"
      refute record.preview =~ mira.id
    end
  end

  test "the confirmation names a person with no name here by their account's identifier, never as someone, and the list gives them no name",
       %{admin: admin, n: n} do
    {:ok, unnamed} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|unnamed-#{n}",
        provider: "github"
      })

    {:ok, identifier} = Users.identifier(instance(), unnamed.id)
    Sanctum.Test.People.admit!(unnamed.id)

    for action <- ["mark_admin", "clear_admin"] do
      assert {:error, {:confirmation_required, %{id: secret}}} = door(admin, action, unnamed.id)

      {:ok, record} =
        Arca.PendingConfirmations.get(
          Sanctum.Context.actor(admin),
          Prima.Confirmation.ref(secret)
        )

      assert Jason.decode!(record.preview)["resource"] == identifier
      refute record.preview =~ "someone"
      refute record.preview =~ unnamed.id
    end

    assert {:ok, %{platform_admin: true}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", unnamed.id))

    assert {:ok, %{people: people}} = Door.handle(admin, %{"action" => "list"})

    # The list names nobody by a name they lack: the person with none
    # carries no name, and the page shows their id.
    assert %{admin: true} = shown = Enum.find(people, &(&1.user_id == unnamed.id))
    refute Map.has_key?(shown, :name)
  end

  # A mark asked about someone here, who was removed before the yes, would
  # let them back: it is refused in words, and nothing is written.
  test "the mark is refused for someone no longer in, and lets nobody back",
       %{admin: admin, mira: mira, n: n} do
    {:ok, identifier} = Users.identifier(instance(), mira.id)
    {:ok, entries} = Sanctum.Door.Store.list(instance())
    allow = Enum.find(entries, &(&1.value == identifier and &1.effect == "allow"))
    {:ok, _} = Sanctum.Door.Store.remove(instance(), allow.id, "allow")

    assert {:error, {:conflict, sentence}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", "@mira-#{n}"))

    assert sentence ==
             "@mira-#{n} is not in this CYFR now, so they were not made an administrator"

    refute Tenancy.platform_admin?(instance(), mira.id)
    assert {:ok, false} = Sanctum.Door.Store.allowed(instance(), "identifier", identifier)
  end

  # A Remove that commits after the question's check and before the mark
  # is never undone: the marking checks where it writes the allow.
  test "the marking itself refuses someone removed after the question, and writes no allow",
       %{ops: ops, mira: mira} do
    {:ok, identifier} = Users.identifier(instance(), mira.id)
    {:ok, entries} = Sanctum.Door.Store.list(instance())
    allow = Enum.find(entries, &(&1.value == identifier and &1.effect == "allow"))
    {:ok, _} = Sanctum.Door.Store.remove(instance(), allow.id, "allow")
    {:ok, row} = Users.get(instance(), mira.id)

    assert {:error, :not_in} = Users.mark_platform_admin(instance(), row, ops.id)
    refute Tenancy.platform_admin?(instance(), mira.id)
    assert {:ok, false} = Sanctum.Door.Store.allowed(instance(), "identifier", identifier)
  end

  test "under its confirmation another person is marked by their name here and allowed, and the mark comes off again",
       %{admin: admin, ops: ops, mira: mira, n: n} do
    {:ok, identifier} = Users.identifier(instance(), mira.id)

    assert {:ok, %{user_id: user_id, platform_admin: true}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", "@mira-#{n}"))

    assert user_id == mira.id
    assert Tenancy.platform_admin?(instance(), mira.id)

    assert {:ok, true} = Sanctum.Door.Store.allowed(instance(), "identifier", identifier)
    assert {:ok, admins} = Users.platform_admins(instance())
    assert Enum.map(admins, & &1.id) == [ops.id, mira.id]

    # The person marked may now take the first administrator's mark away.
    mira_admin = Sanctum.TestContext.session!(mira.id) |> Map.put(:platform_admin, true)

    assert {:ok, %{user_id: cleared, platform_admin: false, message: said}} =
             Sanctum.TestContext.confirming(mira_admin, &door(&1, "clear_admin", ops.id))

    assert cleared == ops.id
    # The owner says what went, and that the person keeps their account.
    {:ok, ops_identifier} = Users.identifier(instance(), ops.id)
    assert said == "#{ops_identifier} is no longer an administrator here and keeps their account."
    refute Tenancy.platform_admin?(instance(), ops.id)

    # Their allow stays, as every administrator's does.
    assert {:ok, true} = Sanctum.Door.Store.allowed(instance(), "identifier", identifier)
  end

  test "the last mark is never taken away", %{admin: admin, ops: ops} do
    assert {:error, {:invalid_argument, sentence}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "clear_admin", ops.id))

    assert sentence =~ "last platform administrator"
    assert Tenancy.platform_admin?(instance(), ops.id)
    assert {:ok, [%{id: id}]} = Users.platform_admins(instance())
    assert id == ops.id
  end

  test "an administrator whose mark was cleared marks and clears nothing, though their session still reads the mark",
       %{admin: admin, ops: ops, mira: mira} do
    assert {:ok, %{platform_admin: true}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", mira.id))

    # Mira's session read her mark; ops then takes it away.
    mira_admin = Sanctum.TestContext.session!(mira.id) |> Map.put(:platform_admin, true)

    assert {:ok, %{platform_admin: false}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "clear_admin", mira.id))

    assert {:error, :platform_admin_required} =
             Sanctum.TestContext.confirming(mira_admin, &door(&1, "clear_admin", ops.id))

    assert {:error, :platform_admin_required} =
             Sanctum.TestContext.confirming(mira_admin, &door(&1, "mark_admin", mira.id))

    assert Tenancy.platform_admin?(instance(), ops.id)
    refute Tenancy.platform_admin?(instance(), mira.id)
  end

  test "a proof given while an administrator stays unspent once the mark is taken away, and the mark given back lets it be used once",
       %{admin: admin, ops: ops, mira: mira} do
    {:ok, _} = Sanctum.TestContext.ensure_platform(mira.id)
    {:ok, ops_row} = Users.get(instance(), ops.id)

    for {action, marked?} <- [{"mark_admin", true}, {"clear_admin", false}] do
      assert {:error, {:confirmation_required, %{id: id}}} = door(admin, action, ops.id)
      {:ok, _} = Users.clear_platform_admin(instance(), ops_row, mira.id)
      row = Sanctum.TestContext.prove!(admin, id)
      proved = %{admin | confirmation_id: id}

      assert {:error, :platform_admin_required} = door(proved, action, ops.id)

      assert {:ok, %{state: "confirmed"}} =
               Arca.PendingConfirmations.get(Sanctum.Context.actor(admin), row.ref)

      {:ok, _} = Users.mark_platform_admin(instance(), ops_row, mira.id)
      assert {:ok, %{platform_admin: ^marked?}} = door(proved, action, ops.id)

      assert {:ok, %{state: "consumed"}} =
               Arca.PendingConfirmations.get(Sanctum.Context.actor(admin), row.ref)

      assert {:error, {:confirmation_required, _}} = door(proved, action, ops.id)
    end
  end

  test "a deny of the person by their id refuses their marking", %{admin: admin, mira: mira} do
    {:ok, _} = Sanctum.Door.Store.deny(instance(), "person", mira.id, admin.user_id)

    assert {:error, {:conflict, "@" <> _ = blocked}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", mira.id))

    assert blocked =~ ~r/^@mira-\d+ is blocked, so they were not made an administrator$/

    refute Tenancy.platform_admin?(instance(), mira.id)
  end

  test "a denied person, a deny of their account and a person no one here is are refused", %{
    admin: admin,
    mira: mira
  } do
    {:ok, identifier} = Users.identifier(instance(), mira.id)
    {:ok, _} = Sanctum.Door.Store.deny(instance(), "identifier", identifier, admin.user_id)

    assert {:error, {:conflict, "@" <> _ = blocked}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", mira.id))

    assert blocked =~ ~r/^@mira-\d+ is blocked, so they were not made an administrator$/

    {:ok, _} = Users.deny(instance(), mira)

    assert {:error, {:conflict, blocked}} =
             Sanctum.TestContext.confirming(admin, &door(&1, "mark_admin", mira.id))

    assert blocked =~ "is blocked, so they were not made an administrator"

    refute Tenancy.platform_admin?(instance(), mira.id)

    assert {:error, {:not_found, "Person", "@nobody-here"}} =
             door(admin, "mark_admin", "@nobody-here")

    assert {:error, {:invalid_argument, _}} = door(admin, "mark_admin", "mira")
  end

  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`); door's other actions are held in
  # `Sanctum.Providers.AthanorMemberDoorToolsTest`.
  test "a mark given and taken away is its declared entry", %{admin: admin, mira: mira} do
    for action <- ["mark_admin", "clear_admin"] do
      Prima.Test.Answers.assert_answer(
        Sanctum.Provider,
        "door",
        action,
        "mark",
        Sanctum.TestContext.confirming(admin, &door(&1, action, mira.id))
      )
    end
  end
end
