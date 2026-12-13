# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.SessionTest do
  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Session

  setup tags do
    # Use Arca.Repo sandbox for test isolation
    Cyfr.Test.Sandbox.setup!(tags)

    # A session is issued only to a person this server knows, against the
    # standing their row was read at.
    ctx =
      Context.build(
        instance: instance(),
        user_id: "github|https://github.com|session-#{System.unique_integer([:positive])}",
        email: "test@example.com",
        provider: "github",
        permissions: [:execute, :read],
        via: :screen
      )
      |> Sanctum.TestContext.issuer!()

    {:ok, ctx: ctx}
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  describe "create/1" do
    test "creates session with valid token", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      assert session.token != nil
      assert byte_size(session.token) > 30
      assert session.user_id == ctx.user_id
      assert session.email == "test@example.com"
      assert session.provider == "github"
    end

    test "sets expiration in the future", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      {:ok, expires_at, _} = DateTime.from_iso8601(session.expires_at)
      now = DateTime.utc_now()

      assert DateTime.compare(expires_at, now) == :gt

      # Default idle timeout is 30 days (720h)
      diff = DateTime.diff(expires_at, now, :hour)
      assert diff >= 719 and diff <= 720
    end

    test "takes the session_ttl_hours setting, with no restart", %{ctx: ctx} do
      Cyfr.Test.Settings.put("session_ttl_hours", 1)

      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, expires_at, _} = DateTime.from_iso8601(session.expires_at)
      diff = DateTime.diff(expires_at, DateTime.utc_now(), :hour)
      assert diff in [0, 1]
    end

    test "each session has unique token", %{ctx: ctx} do
      {:ok, session1} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, session2} = Session.create(ctx, address: Sanctum.private_address(instance()))

      assert session1.token != session2.token
    end

    test "carries no permission bag: a person's session holds every permission", %{ctx: ctx} do
      {:ok, session} =
        Session.create(%{ctx | permissions: MapSet.new([:read])},
          address: Sanctum.private_address(instance())
        )

      refute Map.has_key?(session, :permissions)

      assert {:ok, %{permissions: permissions}} = Session.load(instance(), session.token, :screen)
      assert MapSet.equal?(permissions, MapSet.new(Sanctum.Context.person_permissions()))
      refute MapSet.member?(permissions, :*)
    end
  end

  describe "the address it was made at" do
    test "is recorded, and one the server does not have is refused", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, loaded} = Session.load(instance(), session.token, :screen)
      assert loaded.session_address == Sanctum.private_address(instance())

      for address <- [nil, "https://cyfr.example", "http://localhost:4002"] do
        assert {:error, :invalid_request} = Session.create(ctx, address: address),
               inspect(address)
      end
    end

    test "a boot that no longer has the browser address ends what was signed in there and " <>
           "nothing else",
         %{ctx: ctx} do
      Cyfr.Test.SanctumValues.browser!({:domain, "https://cyfr.example"})
      {:ok, browser} = Session.create(ctx, address: "https://cyfr.example")
      {:ok, private} = Session.create(ctx, address: Sanctum.private_address(instance()))

      # Nothing moved: nothing ends.
      assert {:ok, %{sessions: 0, certificates: 0}} = Session.retire_elsewhere(instance())
      assert {:ok, _ctx} = Session.load(instance(), browser.token, :screen)

      # The browser address changed: what was signed in at it ends, and
      # what was signed in at the private address stands.
      Cyfr.Test.SanctumValues.browser!({:domain, "https://elsewhere.example"})
      assert {:ok, %{sessions: 1, certificates: 0}} = Session.retire_elsewhere(instance())
      assert {:error, :invalid_session} = Session.load(instance(), browser.token, :screen)
      assert {:ok, _ctx} = Session.load(instance(), private.token, :screen)

      # Removing the browser address ends nothing more.
      Cyfr.Test.SanctumValues.browser!(nil)
      assert {:ok, %{sessions: 0}} = Session.retire_elsewhere(instance())
      assert {:ok, _ctx} = Session.load(instance(), private.token, :screen)
    end
  end

  describe "load/3" do
    test "a missing or unknown door raises before the store is read, whatever the token",
         %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      for token <- [session.token, "no such session"], via <- [nil, :tools_call] do
        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Session.load(instance(), token, via)
        end

        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Session.load_sliding(instance(), token, via)
        end

        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Session.load_by_hash(instance(), Session.token_hash(token), via)
        end
      end
    end

    test "returns context for a valid session; a person with no publisher namespace is signed in",
         %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, retrieved_ctx} = Session.load(instance(), session.token, :screen)

      assert retrieved_ctx.user_id == ctx.user_id
      assert retrieved_ctx.email == "test@example.com"
      assert retrieved_ctx.provider == "github"
      # The fixture person has no namespace: a publishing credential, not
      # identity, so the session is as authenticated as anyone's.
      assert retrieved_ctx.authenticated == true
      assert retrieved_ctx.namespace == nil
    end

    test "a session loads authenticated from the users row's namespace, and survives losing every push token" do
      n = System.unique_integer([:positive])
      user_id = "github|https://github.com|sess-#{n}"

      {:ok, row} =
        Sanctum.Test.People.linked(%{
          id: user_id,
          provider: "github",
          email: "sess#{n}@example.com",
          verified: true
        })

      {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance(), row, "sess#{n}")
      user_id = row.id

      ctx =
        Sanctum.Context.build(
          instance: instance(),
          user_id: user_id,
          email: "sess#{n}@example.com",
          provider: "github",
          namespace: "sess#{n}",
          permissions: [:read],
          via: :screen
        )

      {:ok, session} = Sanctum.TestContext.create_session(ctx)

      assert {:ok, %{authenticated: true, namespace: ns}} =
               Session.load(instance(), session.token, :screen)

      assert ns == "sess#{n}"

      # Push tokens are for pushing: none were ever stored, and storing then
      # deleting one changes nothing about who the person is.
      registry = Compendium.RegistryHost.canonical_host()

      person =
        Sanctum.Context.build(
          instance: instance(),
          user_id: user_id,
          authenticated: true,
          auth_method: :session,
          via: :screen
        )

      :ok =
        Compendium.Registry.CredentialStore.put_push_token(
          person,
          registry,
          "sess#{n}",
          "t",
          "personal"
        )

      Sanctum.TestContext.drop_registry_credential!(person, registry, "sess#{n}")
      Sanctum.Namespace.invalidate(instance(), user_id)
      assert {:ok, %{authenticated: true}} = Session.load(instance(), session.token, :screen)
    end

    test "returns error for invalid token", %{ctx: _ctx} do
      assert {:error, :invalid_session} = Session.load(instance(), "invalid_token", :screen)
    end

    test "a loaded session carries the interactive class", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      assert {:ok, %{auth_method: :session}} = Session.load(instance(), session.token, :screen)
    end

    test "returns error for expired session", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      # Manually expire the session by updating the DB directly
      token_hash = :crypto.hash(:sha256, session.token)
      past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:microsecond)

      import Ecto.Query

      from(s in Arca.Schemas.Session, where: s.token_hash == ^token_hash)
      |> Arca.Repo.update_all(set: [expires_at: past])

      assert {:error, :invalid_session} = Session.load(instance(), session.token, :screen)
    end
  end

  describe "refresh/2" do
    test "extends session expiration", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, original_expires, _} = DateTime.from_iso8601(session.expires_at)

      # Wait a tiny bit to ensure different timestamp
      # sleep-ok: the clock ticks so the refreshed expiry differs from the original, as the
      # comment above says
      :timer.sleep(10)

      {:ok, refreshed} = Session.refresh(instance(), session.token)
      {:ok, new_expires, _} = DateTime.from_iso8601(refreshed.expires_at)

      # New expiration should be later than original
      assert DateTime.compare(new_expires, original_expires) in [:gt, :eq]
    end

    test "returns error for invalid token", %{ctx: _ctx} do
      assert {:error, :invalid_session} = Session.refresh(instance(), "invalid_token")
    end
  end

  describe "refresh_if_stale/2" do
    test "no-ops for a freshly created session", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      {:ok, before, _} = DateTime.from_iso8601(session.expires_at)

      assert :ok = Session.refresh_if_stale(instance(), session.token)

      {:ok, after_} = Session.expires_at_by_hash(instance(), Session.token_hash(session.token))
      assert DateTime.compare(after_, before) == :eq
    end

    test "extends a session that is due for refresh", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      # Move expires_at close to now so the session looks stale (last refreshed ~30d ago).
      import Ecto.Query
      token_hash = :crypto.hash(:sha256, session.token)
      soon = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:microsecond)

      from(s in Arca.Schemas.Session, where: s.token_hash == ^token_hash)
      |> Arca.Repo.update_all(set: [expires_at: soon])

      assert :ok = Session.refresh_if_stale(instance(), session.token)

      {:ok, refreshed} = Session.expires_at_by_hash(instance(), token_hash)
      assert DateTime.diff(refreshed, DateTime.utc_now(), :hour) >= 719
    end

    test "is a no-op for invalid tokens", %{ctx: _ctx} do
      assert :ok = Session.refresh_if_stale(instance(), "nope")
    end

    test "establishing slides a session only when it is due, on Sanctum's own pool" do
      import Ecto.Query
      # Focused on the person's own athanor, so the session establishes.
      {local, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      own = Sanctum.Test.People.athanor!(user)

      {:ok, session} =
        Session.create(Sanctum.TestContext.issuer!(%{local | athanor_id: own.id}),
          address: Sanctum.private_address(instance())
        )

      token_hash = :crypto.hash(:sha256, session.token)
      expiry = fn -> elem(Session.expires_at_by_hash(instance(), token_hash), 1) end
      refresh = {Task.Supervisor, :start_child, 2}

      # A fresh session is not due: the load says so and no refresh starts.
      assert {:ok, %Context{}, []} = Session.load_sliding(instance(), session.token, :screen)

      {_ok, calls} =
        traced([refresh], fn ->
          {:ok, _} =
            Sanctum.Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
        end)

      refute started_refresh?(calls)

      # One that is due is slid by the establish that read it.
      soon = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:microsecond)

      from(s in Arca.Schemas.Session, where: s.token_hash == ^token_hash)
      |> Arca.Repo.update_all(set: [expires_at: soon])

      assert {:ok, %Context{}, [:slide]} =
               Session.load_sliding(instance(), session.token, :screen)

      {_ok, calls} =
        traced([refresh], fn ->
          {:ok, _} =
            Sanctum.Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
        end)

      assert started_refresh?(calls)

      Prima.Test.Wait.wait_until(fn ->
        DateTime.diff(expiry.(), DateTime.utc_now(), :hour) >= 719
      end)
    end

    test "no-ops when TTL is infinite", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))
      Cyfr.Test.Settings.put("session_ttl_hours", 0)

      assert :ok = Session.refresh_if_stale(instance(), session.token)
    end
  end

  describe "where and when a session was seen" do
    @safari "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15"

    defp row(token) do
      import Ecto.Query
      hash = Session.token_hash(token)
      Arca.Repo.one!(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash))
    end

    defp seen_ago!(token, seconds) do
      import Ecto.Query
      hash = Session.token_hash(token)

      at =
        DateTime.utc_now() |> DateTime.add(-seconds, :second) |> DateTime.truncate(:microsecond)

      {1, _} =
        Arca.Repo.update_all(from(s in Arca.Schemas.Session, where: s.token_hash == ^hash),
          set: [last_seen_at: at]
        )

      at
    end

    test "a session records the browser and system its user agent names, never the user agent, and was last seen at its sign-in",
         %{ctx: ctx} do
      {:ok, session} =
        Session.create(ctx, user_agent: @safari, address: Sanctum.private_address(instance()))

      row = row(session.token)

      assert {row.browser, row.system} == {"Safari", "macOS"}
      assert row.last_seen_at == row.inserted_at
      refute inspect(Map.from_struct(row)) =~ "Mozilla"

      {:ok, unnamed} = Session.create(ctx, address: Sanctum.private_address(instance()))
      assert {row(unnamed.token).browser, row(unnamed.token).system} == {nil, nil}
    end

    test "a sighting moves last seen once a minute at most" do
      import Ecto.Query
      {local, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local())
      own = Sanctum.Test.People.athanor!(user)

      {:ok, session} =
        Session.create(Sanctum.TestContext.issuer!(%{local | athanor_id: own.id}),
          address: Sanctum.private_address(instance())
        )

      # Seen within the minute: not due, and a sighting writes nothing.
      recent = seen_ago!(session.token, 30)
      assert {:ok, %Context{}, []} = Session.load_sliding(instance(), session.token, :screen)
      assert :ok = Session.seen(instance(), session.token)
      assert row(session.token).last_seen_at == recent

      # Over a minute ago: due, and the establish that read it records it, once.
      stale = seen_ago!(session.token, 120)
      assert {:ok, %Context{}, [:seen]} = Session.load_sliding(instance(), session.token, :screen)

      {:ok, _} =
        Sanctum.Caller.establish(instance(), session.token,
          refresh: false,
          entry: :loopback,
          via: :screen
        )

      Prima.Test.Wait.wait_until(fn ->
        DateTime.compare(row(session.token).last_seen_at, stale) == :gt
      end)

      seen = row(session.token).last_seen_at
      assert DateTime.diff(DateTime.utc_now(), seen, :second) < 60
      assert :ok = Session.seen(instance(), session.token)
      assert row(session.token).last_seen_at == seen
    end
  end

  describe "destroy/3" do
    test "removes session", %{ctx: ctx} do
      {:ok, session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      # Session should exist
      {:ok, _} = Session.load(instance(), session.token, :screen)

      # Destroy it
      assert {:ok, :removed} = Session.destroy(instance(), session.token, :loopback)

      # Session should no longer exist
      assert {:error, :invalid_session} = Session.load(instance(), session.token, :screen)
    end

    test "destroying non-existent session succeeds", %{ctx: _ctx} do
      assert {:ok, :absent} = Session.destroy(instance(), "nonexistent_token", :loopback)
    end
  end

  describe "cleanup/1" do
    test "removes expired sessions", %{ctx: ctx} do
      # Create a valid session
      {:ok, valid_session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      # Create and manually expire another session
      {:ok, expired_session} = Session.create(ctx, address: Sanctum.private_address(instance()))

      token_hash = :crypto.hash(:sha256, expired_session.token)
      past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:microsecond)

      import Ecto.Query

      from(s in Arca.Schemas.Session, where: s.token_hash == ^token_hash)
      |> Arca.Repo.update_all(set: [expires_at: past])

      # Run cleanup
      {:ok, removed_count} = Session.cleanup(instance())
      assert removed_count == 1

      # Valid session should still work
      {:ok, _} = Session.load(instance(), valid_session.token, :screen)

      # Expired session should be gone
      assert {:error, :invalid_session} = Session.load(instance(), expired_session.token, :screen)
    end
  end

  describe "a session a key of the account signed" do
    import Ecto.Query, only: [from: 2]

    alias Sanctum.Test.DirectoryServer

    setup %{ctx: ctx} do
      tls = DirectoryServer.tls()
      DirectoryServer.listen!()
      DirectoryServer.seam!(tls)

      on_exit(fn ->
        Arca.Cache.delete_match(Arca.Cache.Keys.match_identity_unreachable(instance()))
      end)

      directory = DirectoryServer.start!(tls)
      account = DirectoryServer.account!(directory.dir, directory.url)
      :ok = DirectoryServer.account_person!(ctx.user_id, account)
      %{dir: directory.dir, account: account}
    end

    defp sessions(user_id),
      do: Arca.Repo.all(from(s in Arca.Schemas.Session, where: s.user_id == ^user_id))

    defp bound(%{token: token}) do
      {:ok, session} = Arca.SessionStorage.get_session(instance(), Session.token_hash(token))
      {session.kid, session.head}
    end

    test "names its key and the head it was verified under; a head moved since mints nothing",
         %{ctx: ctx, dir: dir, account: account} do
      kid = DirectoryServer.kid(hd(account.devices))
      verified = DirectoryServer.head(account)

      assert {:ok, session} =
               Session.create(ctx,
                 kid: kid,
                 head: verified,
                 address: Sanctum.private_address(instance())
               )

      assert bound(session) == {kid, verified}

      # A key lands after the sign-in verified under `verified`, and a
      # refresh here reads it: a session under the old head is refused.
      moved = DirectoryServer.add_device!(dir, account)

      assert {:ok, %{head_hash: current}} =
               Sanctum.IdentityFreshness.fresh!(instance(), account.identifier)

      assert current == DirectoryServer.head(moved)

      before = sessions(ctx.user_id)

      assert {:error, :stale_head} =
               Session.create(ctx,
                 kid: kid,
                 head: verified,
                 address: Sanctum.private_address(instance())
               )

      assert sessions(ctx.user_id) == before

      # Verified again under the new head, it mints.
      assert {:ok, again} =
               Session.create(ctx,
                 kid: kid,
                 head: current,
                 address: Sanctum.private_address(instance())
               )

      assert bound(again) == {kid, current}
    end

    test "names both or neither, and a person with no account has no head to name",
         %{ctx: ctx, account: account} do
      kid = DirectoryServer.kid(hd(account.devices))
      head = DirectoryServer.head(account)

      assert {:error, :invalid_request} =
               Session.create(ctx, kid: kid, address: Sanctum.private_address(instance()))

      assert {:error, :invalid_request} =
               Session.create(ctx, head: head, address: Sanctum.private_address(instance()))

      # A session no key signed.
      assert {:ok, unsigned} = Session.create(ctx, address: Sanctum.private_address(instance()))
      assert bound(unsigned) == {nil, nil}

      local =
        Context.build(
          instance: instance(),
          user_id: "github|https://github.com|local-#{System.unique_integer([:positive])}",
          email: "local@example.com",
          provider: "github",
          permissions: [:read],
          via: :screen
        )
        |> Sanctum.TestContext.issuer!()

      assert {:error, :stale_head} =
               Session.create(local,
                 kid: kid,
                 head: head,
                 address: Sanctum.private_address(instance())
               )

      assert sessions(local.user_id) == []
    end
  end

  # `fun`'s answer, and the calls this process made to `mfas` while it ran,
  # in order. A process's call trace is not delivered to itself, so a
  # collector takes it; every trace message is delivered before the
  # collector is asked for what it holds.
  defp traced(mfas, fun) do
    test = self()
    collector = spawn_link(fn -> collect(test, []) end)

    on_exit(fn -> for mfa <- mfas, do: :erlang.trace_pattern(mfa, false, [:global]) end)

    # A pattern applies only to a loaded module, so each is loaded first,
    # and one that matched nothing fails here rather than tracing nothing.
    for {module, _function, _arity} = mfa <- mfas do
      Code.ensure_loaded!(module)
      assert :erlang.trace_pattern(mfa, true, [:global]) == 1
    end

    :erlang.trace(test, true, [:call, {:tracer, collector}])

    answer =
      try do
        fun.()
      after
        :erlang.trace(test, false, [:call])
      end

    delivered = :erlang.trace_delivered(test)
    assert_receive {:trace_delivered, ^test, ^delivered}, 5_000
    send(collector, {:done, delivered})
    assert_receive {:collected, ^delivered, calls}, 5_000
    {answer, calls}
  end

  defp collect(test, calls) do
    receive do
      {:trace, ^test, :call, call} -> collect(test, [call | calls])
      {:done, ref} -> send(test, {:collected, ref, Enum.reverse(calls)})
    end
  end

  defp started_refresh?(calls) do
    Enum.any?(calls, fn
      {Task.Supervisor, :start_child, [Sanctum.TaskSupervisor | _]} -> true
      _ -> false
    end)
  end
end
