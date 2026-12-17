# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.CredentialRetirementTest do
  @moduledoc """
  Retirement is permanent, and an issuance answers to the standing its
  context read.

  A denial retires what it retires in one transaction and announces only
  what that transaction committed; an allow restores standing and nothing
  it retired. A context read before a retirement — a signed-in identity, a
  session, a key — carries the generations it read
  (`Sanctum.Context.credential_binding`), and issuing a session or a key
  from it after the restore is refused, because the issuance locks and
  rereads the rows it rests on.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Sanctum.{ApiKey, Caller, Context, Session}
  alias Sanctum.Tenancy.{Athanors, Users}

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)
    :ok
  end

  defp uniq, do: System.unique_integer([:positive])

  defp person!(label) do
    n = uniq()

    {:ok, user} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|#{label}-#{n}",
        provider: "github",
        email: "#{label}#{n}@example.com",
        verified: true
      })

    user
  end

  # A person with their own athanor, as sign-in leaves them.
  defp owner!(label) do
    user = person!(label)
    {user, Sanctum.Test.People.athanor!(user)}
  end

  # What an admitted sign-in carries into session creation: the context the
  # door admitted, resolved and bound by `Sanctum.Tenancy.resolve_status/2`.
  defp admitted!(user) do
    {:ok, ctx} =
      Context.build(
        instance: instance(),
        user_id: user.id,
        email: user.email,
        provider: "github",
        permissions: Context.person_permissions(),
        auth_method: :session,
        authenticated: true,
        via: :screen
      )
      |> Sanctum.Tenancy.resolve_status(force: true)

    ctx
  end

  # A session signed in and established, as a console request holds it.
  defp signed_in!(user) do
    {:ok, session} = Session.create(admitted!(user), address: Sanctum.private_address(instance()))
    {:ok, ctx} = Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    {session, ctx}
  end

  describe "the binding a context carries" do
    test "a sign-in, a session and a key are each bound to what issued them" do
      {user, own} = owner!("bound")
      identity = admitted!(user)

      assert %{
               source_kind: :identity,
               source_id: nil,
               user_generation: 1,
               athanor_generation: 1
             } = identity.credential_binding

      assert identity.athanor_id == own.id

      {session, ctx} = signed_in!(user)
      hash = Session.token_hash(session.token)
      assert ctx.session_token_hash == hash
      assert ctx.credential_binding.source_kind == :session
      assert ctx.credential_binding.source_id == Base.url_encode64(hash, padding: false)
      assert ctx.athanor_id == own.id

      {:ok, %{api_key: key}} = issue(ctx, %{name: "bound-#{uniq()}"})
      {:ok, key_ctx} = Caller.establish(instance(), {:api_key, key}, via: :mcp)
      assert key_ctx.credential_binding.source_kind == :api_key
      assert key_ctx.credential_binding.source_id == key_ctx.api_key_id
      assert key_ctx.athanor_id == own.id
    end

    test "an issuing context without generations is refused, and so is a key with no person" do
      user = person!("unbound")

      bare =
        Context.build(
          instance: instance(),
          user_id: user.id,
          provider: "github",
          permissions: [:*],
          athanor_id: Sanctum.TestContext.athanor_id(),
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      assert {:error, :missing_generation} =
               Session.create(bare, address: Sanctum.private_address(instance()))

      assert {:error, :missing_generation} = issue(bare, %{name: "unbound"})

      # A person focused on an athanor that is not theirs has no standing to
      # issue there, whatever generations the binding names; unfocused, the
      # same binding issues.
      Sanctum.TestContext.athanor!()
      {:ok, snapshot} = Sanctum.Tenancy.generation_snapshot(instance(), user.id, bare.athanor_id)

      unbacked = %{
        bare
        | credential_binding: %{
            source_kind: :identity,
            source_id: nil,
            user_generation: snapshot.user_generation,
            athanor_generation: snapshot.athanor_generation
          }
      }

      assert {:error, :unauthenticated} =
               Session.create(unbacked, address: Sanctum.private_address(instance()))

      assert {:error, :unauthenticated} = issue(unbacked, %{name: "unbacked"})

      assert {:ok, _} =
               Session.create(
                 %{
                   unbacked
                   | athanor_id: nil,
                     credential_binding: %{unbacked.credential_binding | athanor_generation: nil}
                 },
                 address: Sanctum.private_address(instance())
               )

      # A snapshot of another person proves nothing about this context.
      other = person!("other")
      {:ok, snapshot} = Sanctum.Tenancy.generation_snapshot(instance(), other.id, nil)

      assert {:error, :missing_generation} =
               Session.create(%{bare | athanor_id: nil},
                 generation_snapshot: snapshot,
                 address: Sanctum.private_address(instance())
               )

      # A key the server's own principal created stands as a key and can
      # issue nothing.
      own = Sanctum.Test.People.athanor!(user)

      system_key =
        Context.build(
          instance: instance(),
          user_id: "system",
          athanor_id: own.id,
          permissions: [:*],
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      {:ok, snapshot} = Sanctum.Tenancy.generation_snapshot(instance(), user.id, own.id)

      {:ok, %{api_key: raw}} =
        issue(%{system_key | user_id: user.id}, %{name: "orphan-#{uniq()}"},
          generation_snapshot: snapshot
        )

      {1, _} =
        Arca.Repo.update_all(
          from(k in Arca.Schemas.ApiKey, where: k.created_by == ^user.id),
          set: [created_by: "system"]
        )

      {:ok, orphan_ctx} = Caller.establish(instance(), {:api_key, raw}, via: :mcp)
      assert orphan_ctx.credential_binding == nil

      # No person stands behind it to confirm what it would issue.
      assert {:error, {:surface_not_permitted, :api_key}} =
               ApiKey.create(orphan_ctx, %{name: "from-orphan"})
    end
  end

  describe "a context read before a retirement" do
    test "a sign-in admitted before a denial cannot mint a session after the allow" do
      {user, _own} = owner!("pre-deny")
      identity = admitted!(user)

      {:ok, denied} = Users.deny(instance(), user)
      {:ok, _} = Users.allow(instance(), denied)

      assert {:error, :stale_generation} =
               Session.create(identity, address: Sanctum.private_address(instance()))

      # A sign-in after the allow reads the new generation and is admitted.
      assert {:ok, _} =
               Session.create(admitted!(user), address: Sanctum.private_address(instance()))
    end

    test "a session context established before a denial cannot issue a key after the allow" do
      {user, _own} = owner!("pre-deny-key")
      {session, ctx} = signed_in!(user)

      {:ok, denied} = Users.deny(instance(), user)
      {:ok, _} = Users.allow(instance(), denied)

      # Refused at the confirmation's standing check, the denial having
      # retired the session, or at the issuance's generation check.
      assert {:error, reason} = issue(ctx, %{name: "late-#{uniq()}"})
      assert reason in [:stale_generation, :unauthenticated, :not_authenticated]

      # And the session itself stays retired: the allow restores no
      # credential, and signing in again mints a different one.
      assert {:error, _} = Session.load(instance(), session.token, :screen)
      {fresh, _ctx} = signed_in!(user)
      refute fresh.token == session.token
    end

    test "a context read before an archive cannot issue in the athanor after the reopen" do
      {user, own} = owner!("pre-archive")
      {_session, ctx} = signed_in!(user)
      {:ok, ctx} = Context.focus(ctx, own.id)
      {:ok, %{api_key: _}} = issue(ctx, %{name: "in-own-#{uniq()}"})

      archived = Sanctum.TestContext.archive!(own.id)
      assert archived.security_generation == 2
      reopened = Sanctum.TestContext.reopen!(own.id)
      assert reopened.security_generation == 3

      assert {:error, :stale_generation} = issue(ctx, %{name: "late-#{uniq()}"})

      # Focusing again is a new standing read, and issues; the context read
      # before the archive still cannot rotate what the new one minted.
      {:ok, refocused} = Context.focus(ctx, own.id)
      fresh = "fresh-#{uniq()}"
      assert {:ok, _} = issue(refocused, %{name: fresh})
      assert {:error, :stale_generation} = rotate(ctx, fresh)
      assert {:ok, _} = rotate(refocused, fresh)
    end
  end

  describe "deny/2 and allow/2" do
    test "announce exactly what the denial committed" do
      {user, own} = owner!("announce")
      {session, _ctx} = signed_in!(user)
      hash = Session.token_hash(session.token)
      Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.sessions())

      attach([[:cyfr, :sanctum, :caller, :invalidated], [:cyfr, :sanctum, :athanor, :archived]])

      assert {:ok, denied} = Users.deny(instance(), user)
      assert denied.status == "denied"
      assert denied.security_generation == 2
      assert denied.denied_at

      assert_receive %Cyfr.Bus.Session{kind: :revoked, user_id: uid, reason: :denied}
      assert uid == user.id
      assert_receive {:telemetry, [:cyfr, :sanctum, :caller, :invalidated], %{hash: ^hash}}
      assert_receive {:telemetry, [:cyfr, :sanctum, :athanor, :archived], %{athanor_id: own_id}}
      assert own_id == own.id
    end

    test "a failed denial announces nothing and leaves the person's credentials standing" do
      {user, own} = owner!("silent")
      {session, _ctx} = signed_in!(user)
      Cyfr.Bus.subscribe_global(instance(), Cyfr.Bus.sessions())

      attach([[:cyfr, :sanctum, :caller, :invalidated], [:cyfr, :sanctum, :athanor, :archived]])

      failure = fail_session_delete!()

      assert {:error, :database_error} = Users.deny(instance(), user)

      # A denial announces from its caller's process before it returns.
      refute_received %Cyfr.Bus.Session{kind: :revoked}
      refute_received {:telemetry, _, _}
      assert {:ok, %{status: "active"}} = Users.get(instance(), user.id)
      assert {:ok, %{status: "active"}} = Athanors.get(instance(), own.id)
      assert {:ok, _} = Session.load(instance(), session.token, :screen)

      clear!(failure)
    end

    test "a repeated denial answers the denied person and moves no generation" do
      {user, _own} = owner!("twice")
      {:ok, denied} = Users.deny(instance(), user)
      assert {:ok, again} = Users.deny(instance(), denied)
      assert again.status == "denied"
      assert again.security_generation == 2
    end

    test "a restore past the server's cap leaves the person denied" do
      {user, own} = owner!("capped")
      {:ok, denied} = Users.deny(instance(), user)
      {:ok, count} = Athanors.count(instance())
      Cyfr.Test.Settings.put("max_athanors", count)

      assert {:error, {:limit_reached, :max_athanors, ^count}} = Users.allow(instance(), denied)
      assert {:ok, %{status: "denied", security_generation: 2}} = Users.get(instance(), user.id)
      assert {:ok, %{status: "archived"}} = Athanors.get(instance(), own.id)
    end
  end

  # ---- helpers ---------------------------------------------------------------

  defp attach(events) do
    handler = "retirement-#{uniq()}"
    test = self()

    :telemetry.attach_many(
      handler,
      events,
      fn event, _measure, meta, _ -> send(test, {:telemetry, event, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp fail_session_delete! do
    Arca.Repo.query!(
      "CREATE TRIGGER retire_fail BEFORE DELETE ON sessions " <>
        "BEGIN SELECT RAISE(ABORT, 'injected'); END"
    )

    :retire_fail
  end

  defp clear!(:retire_fail), do: Arca.Repo.query!("DROP TRIGGER retire_fail")

  # A key issued, or rotated, as a person issues one: under the
  # confirmation they proved (`Sanctum.TestContext.confirmed_change/4`),
  # then the call with the issuance options the test names.
  defp issue(ctx, opts, issuance \\ []) do
    ctx
    |> Sanctum.TestContext.confirmed_change("key.create", opts, opts[:name])
    |> ApiKey.create(opts, issuance)
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp rotate(ctx, name) do
    ctx
    |> Sanctum.TestContext.confirmed_change("key.rotate", %{name: name}, name)
    |> ApiKey.rotate(name)
  end
end

defmodule Sanctum.CredentialRetirementLockTest do
  @moduledoc """
  An issuance from a context read before a denial, and the denial, on two
  real connections outside the sandbox: the issuance that waits behind
  the denial reads what it committed and refuses.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Sanctum.{Context, Session}

  # Bound to the suite's CYFR, so the repo's calls, and the sandbox's own,
  # reach its pool from this unentered test process and its tasks.
  defp unboxed(fun),
    do:
      Arca.Instance.bind(Arca.Test.SuiteBoot.instance(), fn ->
        Ecto.Adapters.SQL.Sandbox.unboxed_run(Arca.Repo, fun)
      end)

  defp uniq, do: System.unique_integer([:positive])

  test "a session minted from a context read before the denial is refused after it" do
    n = uniq()

    # Registered before anything commits: a setup that fails part-way
    # still removes what it wrote, found by the names it gave them.
    on_exit(fn -> unboxed(fn -> cleanup!(n) end) end)

    {user, _own, identity} =
      unboxed(fn ->
        {:ok, user} =
          Sanctum.Test.People.linked(%{
            id: "github|https://github.com|race-#{n}",
            provider: "github",
            email: "race#{n}@example.com",
            verified: true
          })

        own = Sanctum.Test.People.athanor!(user)

        {:ok, identity} =
          Context.build(
            instance: Arca.Test.SuiteBoot.instance(),
            user_id: user.id,
            email: user.email,
            provider: "github",
            permissions: Context.person_permissions(),
            auth_method: :session,
            authenticated: true,
            via: :screen
          )
          |> Sanctum.Tenancy.resolve_status(force: true)

        {user, own, identity}
      end)

    test = self()

    denier =
      Task.async(fn ->
        unboxed(fn ->
          Arca.SecurityTransitions.deny_user(
            Prima.Actor.system(Arca.Test.SuiteBoot.instance()),
            user.id,
            slot: :none,
            verify: fn _rows ->
              send(test, :denial_holds)

              receive do
                :go -> :ok
              end
            end
          )
        end)
      end)

    kill_on_exit(denier.pid)
    assert_receive :denial_holds, 5_000

    issuer =
      Task.async(fn ->
        unboxed(fn ->
          Session.create(identity, address: Sanctum.private_address(identity.instance))
        end)
      end)

    kill_on_exit(issuer.pid)
    refute Task.yield(issuer, 300), "the session was decided while the denial held the person"

    send(denier.pid, :go)
    assert {:ok, _} = Task.await(denier, 25_000)
    assert {:error, :unauthenticated} = Task.await(issuer, 25_000)

    refute unboxed(fn -> Arca.Repo.exists?(where(Arca.Schemas.Session, user_id: ^user.id)) end)
  end

  # Killed when the test ends, passing or not, and gone before the
  # cleanup registered ahead of it runs.
  defp kill_on_exit(pid) do
    on_exit(fn ->
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end)
  end

  defp cleanup!(n) do
    user_ids =
      Arca.Repo.all(
        from(u in Arca.Schemas.User, where: u.email == ^"race#{n}@example.com", select: u.id)
      )

    athanor_ids =
      Arca.Repo.all(
        from(a in Arca.Schemas.Athanor, where: a.owner_user_id in ^user_ids, select: a.id)
      )

    Arca.Repo.delete_all(where(Arca.Schemas.Session, [s], s.user_id in ^user_ids))
    Arca.Repo.delete_all(where(Arca.Schemas.ApiKey, [k], k.created_by in ^user_ids))

    held =
      Arca.Repo.all(
        from(p in Arca.Schemas.PersonIdentity,
          where: p.user_id in ^user_ids,
          select: p.identifier
        )
      )

    # The allow each admission wrote of its person's account.
    Arca.Repo.delete_all(where(Arca.Schemas.ServerAllowlistEntry, [e], e.value in ^held))
    Arca.Repo.delete_all(where(Arca.Schemas.PersonIdentity, [p], p.user_id in ^user_ids))
    Arca.Repo.delete_all(where(Arca.Schemas.User, [u], u.id in ^user_ids))
    Arca.Repo.delete_all(where(Arca.Schemas.Athanor, [a], a.id in ^athanor_ids))
  end
end
