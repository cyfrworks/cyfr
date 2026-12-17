# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.TenancyContinuationTest do
  @moduledoc """
  A recovered turn continues as the person, with the person's surface,
  under the origin its row stores, or not at all: a missing or unknown
  origin is refused before anything is read, and a person not in this
  CYFR (denied, or removed by the door) whose athanor stands, a turn in an
  athanor not the person's and an archived athanor are refused, never
  degraded.
  """

  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Arca.Test.SuiteBoot
  alias Sanctum.Tenancy
  alias Sanctum.Tenancy.Users

  setup tags do
    Arca.Test.Sandbox.setup!(tags)

    n = System.unique_integer([:positive])

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|cont#{n}",
        provider: "github",
        email: "cont#{n}@example.com",
        verified: true,
        name: "Cont #{n}"
      })

    {:ok, user: user, athanor: Sanctum.Test.People.athanor!(user), instance: SuiteBoot.instance()}
  end

  test "the athanor's person continues with the person's surface, under the stored origin", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    assert {:ok, ctx} =
             Tenancy.continuation(instance, user.id, athanor.id, "interactive", :assistant)

    assert ctx.user_id == user.id and ctx.athanor_id == athanor.id
    assert ctx.auth_method == :session and ctx.authenticated
    assert ctx.scope == :athanor
    assert ctx.origin == :interactive
    assert MapSet.equal?(ctx.permissions, MapSet.new(Sanctum.Atoms.person_permissions()))
    assert {:ok, :interactive} = Sanctum.Consent.Authz.authorize_interactive(ctx)
  end

  test "the origin is the stored one, as the row spells it, never the person's", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    # A programmatic turn a person continues — a launch its turn decided, a
    # turn recovered after a restart — stays programmatic.
    for origin <- Prima.Origin.values() do
      assert {:ok, %{origin: ^origin}} =
               Tenancy.continuation(
                 instance,
                 user.id,
                 athanor.id,
                 Prima.Origin.to_wire(origin),
                 :assistant
               )
    end
  end

  test "a missing or unknown origin is refused before anything is read", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    for origin <- [nil, "batch", :batch, :interactive, "", "Interactive", 1] do
      assert {:error, :no_origin} =
               Tenancy.continuation(instance, user.id, athanor.id, origin, :assistant)
    end

    # Nothing was read: a person and an athanor that do not exist would
    # otherwise answer `:denied`.
    assert {:error, :no_origin} =
             Tenancy.continuation(instance, "usr_nobody", "ath_nowhere", nil, :assistant)

    assert {:error, :denied} =
             Tenancy.continuation(
               instance,
               "usr_nobody",
               "ath_nowhere",
               "interactive",
               :assistant
             )
  end

  test "a turn in an athanor not the person's, or in none, and an unknown person, are refused",
       %{user: user, instance: instance} do
    n = System.unique_integer([:positive])

    {:ok, someone} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|cont-other#{n}",
        provider: "github"
      })

    other = Sanctum.Test.People.athanor!(someone)

    assert {:error, :not_member} =
             Tenancy.continuation(instance, user.id, other.id, "programmatic", :assistant)

    assert {:error, :not_member} =
             Tenancy.continuation(instance, user.id, "ath_nowhere", "programmatic", :assistant)

    assert {:error, :denied} =
             Tenancy.continuation(instance, "usr_nobody", other.id, "programmatic", :assistant)
  end

  test "a denied person is refused even while their athanor stands", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    # The denial archives the person's athanor; put back by hand, it is
    # their own and active.
    {:ok, _} = Users.deny(instance, user)

    Arca.Repo.update_all(from(a in Arca.Schemas.Athanor, where: a.id == ^athanor.id),
      set: [status: "active"]
    )

    assert {:ok, %{status: "active", owner_user_id: owner}} =
             Sanctum.Tenancy.Athanors.get(instance, athanor.id)

    assert owner == user.id

    assert {:error, :denied} =
             Tenancy.continuation(instance, user.id, athanor.id, "schedule", :assistant)
  end

  test "a person whose athanor was archived is refused", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    Sanctum.TestContext.archive!(athanor.id)
    # Archiving deletes nothing: the athanor stays the person's, and refuses.
    assert {:error, :archived} =
             Tenancy.continuation(instance, user.id, athanor.id, "webhook", :assistant)
  end

  # Removed by the door (its allow gone, then its walk), as Remove leaves
  # them: still a row, an athanor that stands, and nothing that acts for
  # them while they are out (the one question: Sanctum.Door.admit_person).
  defp removed!(user, instance) do
    {:ok, identifier} = Users.identifier(instance, user.id)

    allow =
      case Arca.Doors.find(Prima.Actor.system(instance), "identifier", identifier) do
        {:ok, entry} -> entry
        {:error, :not_found} -> Sanctum.Test.People.admit!(user, instance)
      end

    assert {:ok, :allowed} = Sanctum.Door.admit_person(instance, user)
    {:ok, _gone} = Sanctum.Door.Store.remove(instance, allow.id, "allow")
    {:ok, _walked} = Sanctum.Door.reconcile(instance)
    assert {:error, :not_allowed} = Sanctum.Door.admit_person(instance, user)
  end

  test "a removed person's turn does not continue", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    removed!(user, instance)

    refute match?(
             {:ok, _ctx},
             Tenancy.continuation(instance, user.id, athanor.id, "schedule", :schedule)
           )
  end

  test "a removed person's schedule, webhook or token does not fire", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    removed!(user, instance)
    refute Tenancy.channel_active?(instance, athanor.id, user.id)
  end

  test "a program a removed person started does not stand on", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    actor = Prima.Actor.in_athanor(instance, athanor.id)
    {:ok, before} = Arca.ExecutionStanding.current(actor, athanor.id)
    removed!(user, instance)
    {:ok, now} = Arca.ExecutionStanding.current(actor, athanor.id)
    refute {now.status, now.security_generation} == {before.status, before.security_generation}
  end

  test "back by an invitation, their turns, schedules, webhooks and tokens go on from then", %{
    user: user,
    athanor: athanor,
    instance: instance
  } do
    removed!(user, instance)
    refute Tenancy.channel_active?(instance, athanor.id, user.id)

    # The allow an invitation's redemption writes of their account.
    Sanctum.Test.People.admit!(user, instance)

    assert Tenancy.channel_active?(instance, athanor.id, user.id)

    assert {:ok, %{user_id: user_id}} =
             Tenancy.continuation(instance, user.id, athanor.id, "schedule", :schedule)

    assert user_id == user.id
  end
end
