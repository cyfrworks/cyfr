# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Tenancy.UsersTest do
  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Tenancy.{Athanors, Users}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp info(n, overrides) do
    Map.merge(
      %{
        id: "github|https://github.com|#{n}",
        provider: "github",
        email: "P#{n}@Example.com",
        verified: true,
        name: "Person #{n}"
      },
      overrides
    )
  end

  defp person(n, overrides \\ %{}) do
    {:ok, user} = Sanctum.Test.People.linked(info(n, overrides))
    user
  end

  # A person with no athanor of their own yet: the row alone.
  defp unhoused do
    now = DateTime.utc_now()

    {:ok, %{id: user_id}} =
      Arca.Test.People.mint(
        Prima.Actor.system(instance()),
        %{
          id: Prima.UUID7.generate_id(Prima.PersonId.prefix()),
          first_seen_at: now,
          last_seen_at: now,
          created_at: now,
          updated_at: now
        }
      )

    {:ok, user} = Users.get(instance(), user_id)
    user
  end

  # How a person is named to anyone: their display name, else @ and their
  # recorded name, else someone; their email and their id never, not even
  # for a row that cannot be read.
  describe "public_name/2" do
    defp named!(user, name) do
      {:ok, _user} = Users.set_namespace(instance(), user, name)
      user.id
    end

    test "a display name comes first, then the recorded name, then someone, never the email" do
      n = System.unique_integer([:positive])

      everything = person(n, %{name: "Mira"})
      assert Users.public_name(instance(), named!(everything, "mira-#{n}")) == "Mira"

      email = person(n + 1, %{name: nil})
      assert Users.public_name(instance(), named!(email, "only-#{n}")) == "@only-#{n}"

      name_only = person(n + 2, %{name: nil, email: nil})
      assert Users.public_name(instance(), named!(name_only, "plain-#{n}")) == "@plain-#{n}"

      email_alone = person(n + 3, %{name: nil})
      assert Users.public_name(instance(), email_alone.id) == "someone"

      nothing = person(n + 4, %{name: nil, email: nil})
      assert Users.public_name(instance(), nothing.id) == "someone"
      refute Users.public_name(instance(), nothing.id) =~ nothing.id
    end

    test "no person, or one that cannot be read, is someone and never their id" do
      assert Users.public_name(instance(), nil) == "someone"
      assert Users.public_name(instance(), "usr_" <> String.duplicate("0", 26)) == "someone"
    end
  end

  test "email is stored lowercased and is not unique — two people may share one" do
    a = person(1, %{email: "Same@Example.com"})
    b = person(2, %{id: "google|https://accounts.google.com|2", email: "same@example.com"})
    assert a.email == "same@example.com"
    assert b.email == "same@example.com"
    refute a.id == b.id
  end

  test "a person is found by an account's identifier alone: synthetic principal ids and bare ids name no one" do
    for id <- ["system", "_seed", "_health_probe", "webhook:orders", "aqua", "no-pipes", "usr_x"] do
      assert {:error, :not_found} = Users.get_by_identifier(instance(), id)
    end

    # A row's id is a person's, never a synthetic principal's.
    refute Prima.PersonId.person?("system")
    refute Prima.PersonId.person?("webhook:orders")
    assert Prima.PersonId.person?("usr_01")
  end

  test "list/2 pages the people the server knows" do
    a = person(7)
    b = person(8)
    all = Users.list(instance()) |> Enum.map(& &1.id)
    assert a.id in all and b.id in all
    assert length(Users.list(instance(), limit: 1)) == 1
    assert Users.list(instance(), limit: 1) != Users.list(instance(), limit: 1, offset: 1)
  end

  test "prefs are a merged JSON document" do
    u = person(3)
    assert Users.prefs(u) == %{}
    {:ok, u} = Users.put_prefs(instance(), u, %{"mode" => "lite"})
    {:ok, u} = Users.put_prefs(instance(), u, %{"theme" => "dark"})
    assert Users.prefs(u) == %{"mode" => "lite", "theme" => "dark"}
  end

  test "own_athanor?/3 reads the owner" do
    u = unhoused()

    # Known, but no furnace minted yet.
    refute Users.own_athanor?(instance(), u.id, "ath_anything")

    {:ok, personal} =
      Athanors.create(instance(), %{
        name: "P7",
        slug: "p7-#{System.unique_integer([:positive])}",
        owner_user_id: u.id,
        created_by: u.id
      })

    assert Users.own_athanor?(instance(), u.id, personal.id)
    refute Users.own_athanor?(instance(), u.id, "ath_elsewhere")
    # A context with no person (the public or an internal one) is never at home.
    refute Users.own_athanor?(instance(), nil, personal.id)
  end

  test "an athanor whose owner is the person is theirs to every reader" do
    u = unhoused()
    Arca.Test.People.admit!(u.id)

    {:ok, own} =
      Athanors.create(instance(), %{
        name: "P8",
        slug: "p8-#{System.unique_integer([:positive])}",
        owner_user_id: u.id,
        created_by: u.id
      })

    ctx =
      Context.build(
        instance: instance(),
        user_id: u.id,
        auth_method: :session,
        authenticated: true,
        scope: :athanor,
        permissions: Context.person_permissions(),
        via: :screen
      )

    assert {:ok, %Context{athanor_id: own_id}} = Context.focus(ctx, own.id)
    assert own_id == own.id
    assert Users.own_athanor?(instance(), u.id, own.id)

    assert {:ok, %Context{athanor_id: ^own_id}} =
             Sanctum.Tenancy.continuation(instance(), u.id, own.id, "interactive", :assistant)

    # The denial archives the athanor by its owner, and the allow reopens it.
    assert {:ok, _} = Users.deny(instance(), u)
    assert {:ok, %{status: "archived"}} = Athanors.get(instance(), own.id)
    assert {:ok, _} = Users.allow(instance(), %{u | status: "denied"})
    assert {:ok, %{status: "active"}} = Athanors.get(instance(), own.id)
  end

  test "deny ejects: sessions and keys revoked, own athanor archived" do
    u = person(4)
    personal = Sanctum.Test.People.athanor!(u)

    ctx =
      Context.build(
        instance: instance(),
        user_id: u.id,
        athanor_id: personal.id,
        provider: "github",
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, session} = Sanctum.TestContext.create_session(ctx)
    {:ok, %{api_key: key}} = Sanctum.TestContext.create_key(ctx, %{name: "k4"})

    Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.sessions())

    assert {:ok, denied} = Users.deny(instance(), u)
    assert denied.status == "denied"
    assert denied.denied_at

    assert {:error, _} = Sanctum.Session.load(instance(), session.token, :screen)
    assert_receive %Cyfr.Bus.Session{kind: :revoked, user_id: uid}
    assert uid == u.id
    assert {:error, :revoked} = Sanctum.ApiKey.validate(instance(), key, [])
    assert {:ok, %{status: "archived"}} = Athanors.get(instance(), personal.id)

    # allow reverses the standing and reopens the athanor, which its person
    # focuses again; the credentials stay revoked
    assert {:ok, %{status: "active"}} = Users.allow(instance(), denied)
    assert {:ok, %{status: "active"}} = Athanors.get(instance(), personal.id)
    assert {:ok, %{athanor_id: focused}} = Context.focus(%{ctx | athanor_id: nil}, personal.id)
    assert focused == personal.id
    assert {:error, :revoked} = Sanctum.ApiKey.validate(instance(), key, [])
  end

  # A denial revokes every share of the person's own athanor in its
  # transaction, and each is announced once it committed, so recipients in
  # other athanors read what they are offered again. No person acts.
  test "deny announces every share it revoked, once" do
    terry = Arca.Test.Shares.owner!()
    share = Arca.Test.Shares.share!(terry.actor, Arca.Test.Shares.entry!(terry.actor).id)
    {:ok, u} = Users.get(instance(), terry.user.id)

    # The handler runs in the denying process: a denial that returned has
    # announced.
    Sanctum.Test.ShareAnnouncements.listen()
    assert {:ok, %{status: "denied"}} = Users.deny(instance(), u)

    share_id = share.id

    assert_receive {:share_announced, :revoked,
                    %{share_id: ^share_id, kind: :revoked, user_id: nil}}

    refute_received {:share_announced, _kind, %{share_id: ^share_id}}

    # A denial again finds no active share, and announces none.
    assert {:ok, _} = Users.deny(instance(), u)
    refute_received {:share_announced, _kind, %{share_id: ^share_id}}
  end

  test "revalidate drops a denied person's session context to unauthenticated" do
    u = person(5)

    ctx =
      Context.build(
        instance: instance(),
        user_id: u.id,
        athanor_id: Sanctum.TestContext.athanor_id(),
        permissions: [:*],
        scope: :athanor,
        auth_method: :session,
        authenticated: true,
        via: :screen
      )

    {:ok, _} = Users.deny(instance(), u)
    {:ok, out} = Sanctum.Tenancy.revalidate(ctx)
    refute out.authenticated
    assert out.athanor_id == nil
  end
end
