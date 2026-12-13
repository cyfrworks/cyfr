# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.CallerTest do
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Sanctum.Caller
  alias Sanctum.Context
  alias Sanctum.Session

  setup tags do
    Arca.Test.Sandbox.setup!(tags)
    :ok
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  defp new_user do
    n = System.unique_integer([:positive])

    %{
      user_id: "github|https://github.com|caller-#{n}",
      email: "caller#{n}@example.com",
      slug: "callerns#{n}"
    }
  end

  # The identity signs in: from then on the person is named by their own id.
  defp claim!(user) do
    {:ok, row} =
      Sanctum.Test.People.linked(%{
        id: user.user_id,
        provider: "github",
        email: user.email,
        verified: true
      })

    {:ok, _} = Sanctum.Tenancy.Users.set_namespace(instance(), row, user.slug)
    %{user | user_id: row.id}
  end

  # A signed-in person with no publisher namespace: the users row and
  # their own athanor alone.
  defp known!(user) do
    {:ok, row} =
      Sanctum.Test.People.linked(%{
        id: user.user_id,
        provider: "github",
        email: user.email,
        verified: true
      })

    %{user | user_id: row.id}
  end

  # A session made at `address`, the private address by default: the
  # loopback entry's.
  defp session_for(
         user,
         attrs \\ [],
         address \\ Sanctum.private_address(instance())
       ) do
    ctx =
      Context.build(
        Keyword.merge(
          [
            instance: instance(),
            user_id: user.user_id,
            email: user.email,
            provider: "github",
            namespace: user[:namespace],
            permissions: [:*],
            auth_method: :session,
            via: :screen,
            authenticated: true
          ],
          attrs
        )
      )

    {:ok, session} =
      Session.create(ctx,
        generation_snapshot: Sanctum.TestContext.snapshot!(ctx),
        address: address
      )

    session
  end

  # The person's own athanor, which their admission made: the one a
  # session of theirs resolves to.
  defp member!(user) do
    {:ok, athanor} = Sanctum.Tenancy.Athanors.get_by_owner(instance(), user.user_id)
    {user, athanor}
  end

  describe "establish/3" do
    test "a claimed member's token becomes a finished Context" do
      {user, home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, %Context{} = ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert ctx.authenticated
      assert ctx.namespace == user.slug
      assert ctx.athanor_id == home.id
      assert :ok == Context.tenant_ok(ctx)
    end

    test "focus follows a coordinate, and refuses a non-member's" do
      {user, home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, %Context{athanor_id: focused}} =
               Caller.establish(instance(), session.token,
                 focus: home.id,
                 entry: :loopback,
                 via: :screen
               )

      assert focused == home.id

      other = new_user() |> claim!()
      other_session = session_for(Map.put(other, :namespace, other.slug))

      # `home` is not the other person's: an outsider is told what a
      # missing athanor tells them.
      assert {:error, :not_found} =
               Caller.establish(instance(), other_session.token,
                 focus: home.id,
                 entry: :loopback,
                 via: :screen
               )

      assert {:error, :not_found} =
               Caller.establish(instance(), session.token,
                 focus: "ath_does_not_exist",
                 entry: :loopback,
                 via: :screen
               )
    end

    test "a session whose person has no publisher namespace is established like any other" do
      {user, athanor} = new_user() |> known!() |> member!()
      session = session_for(user, namespace: nil)

      assert {:ok, %Context{} = ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert ctx.user_id == user.user_id
      assert ctx.authenticated
      assert ctx.namespace == nil
      assert ctx.athanor_id == athanor.id
    end

    test "no token, a blank token, and an unknown token are unauthenticated" do
      assert {:error, :unauthenticated} =
               Caller.establish(instance(), nil, entry: :loopback, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), "", entry: :loopback, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), "cyfr_sess_not_a_real_token",
                 entry: :loopback,
                 via: :screen
               )
    end

    test "a person left with nowhere to work holds no session: a denial archives the athanor " <>
           "and the session with it" do
      # Every admission mints the person's athanor, and the denial is the
      # one door that archives it; it revokes the person's sessions in the
      # same transaction, so the session a person carried is refused as
      # signed out, never established into an athanor they no longer have.
      {user, home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, %Context{athanor_id: id}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert id == home.id

      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), user.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), row)

      assert {:ok, %{status: "archived"}} = Sanctum.Tenancy.Athanors.get(instance(), home.id)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end
  end

  describe "a session's address" do
    @browser_address "https://cyfr.example"

    setup do
      Sanctum.TestContext.change_values!(
        &put_in(&1.addresses.browser, {:domain, @browser_address})
      )

      :ok
    end

    test "a session made at the private address is refused at the browser address, and the " <>
           "reverse" do
      {user, _home} = new_user() |> claim!() |> member!()
      user = Map.put(user, :namespace, user.slug)
      private = session_for(user)
      browser = session_for(user, [], @browser_address)

      assert {:ok, %Context{entry: :loopback}} =
               Caller.establish(instance(), private.token, entry: :loopback, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), private.token, entry: :proxy, via: :screen)

      assert {:ok, %Context{entry: :proxy}} =
               Caller.establish(instance(), browser.token, entry: :proxy, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), browser.token, entry: :loopback, via: :screen)

      # A request no listener tagged is at no address.
      assert {:error, :unauthenticated} =
               Caller.establish(instance(), private.token, via: :screen)
    end

    test "a session warm in the memo at its own address is still refused at the other" do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 60_000)
      on_exit(fn -> Arca.Cache.delete_match({:established, :_, :_, :_}) end)

      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      refute Arca.Cache.match(Arca.Cache.Keys.match_established(instance(), hash)) == []

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), session.token, entry: :proxy, via: :screen)

      # The memo answered and still holds the context: the refusal is the
      # address's, not a miss.
      refute Arca.Cache.match(Arca.Cache.Keys.match_established(instance(), hash)) == []

      assert {:ok, %Context{entry: :loopback}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end

    test "a retained context is refused at revalidation once its entry is not its session's " <>
           "address" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert {:ok, %Context{entry: :loopback}} = Caller.revalidate_session(ctx)
      assert {:error, :unauthenticated} = Caller.revalidate_session(%{ctx | entry: :proxy})
    end
  end

  describe "establish_context/2" do
    test "a namespace-holding unauthenticated context is denied" do
      user = new_user() |> claim!()

      ctx =
        Context.build(
          instance: instance(),
          user_id: user.user_id,
          email: user.email,
          provider: "github",
          authenticated: false,
          via: :screen
        )

      assert {:error, {:denied, %Context{}}} = Caller.establish_context(ctx, via: :screen)
    end

    test "an unauthenticated context without a namespace is denied just the same" do
      user = new_user()

      ctx =
        Context.build(
          instance: instance(),
          user_id: user.user_id,
          email: user.email,
          provider: "github",
          authenticated: false,
          via: :screen
        )

      assert {:error, {:denied, _ctx}} = Caller.establish_context(ctx, via: :screen)
    end

    test "a missing or unknown door raises on the denied path and on the established one" do
      user = new_user() |> claim!()

      for authenticated <- [false, true], opts <- [[], [via: nil], [via: :tools_call]] do
        ctx =
          Context.build(
            instance: instance(),
            user_id: user.user_id,
            email: user.email,
            provider: "github",
            authenticated: authenticated,
            via: :screen
          )

        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Caller.establish_context(ctx, opts)
        end
      end
    end

    test "a denied context carries the door it was established for" do
      user = new_user() |> claim!()

      ctx =
        Context.build(
          instance: instance(),
          user_id: user.user_id,
          email: user.email,
          provider: "github",
          authenticated: false,
          via: :screen
        )

      assert {:error, {:denied, %Context{via: :mcp}}} = Caller.establish_context(ctx, via: :mcp)
    end
  end

  describe "the establish memo" do
    setup do
      original = Application.get_env(:sanctum, :caller_memo_ttl_ms)
      Application.put_env(:sanctum, :caller_memo_ttl_ms, 60_000)

      on_exit(fn ->
        Arca.Cache.delete_match({:established, :_, :_, :_})

        if original,
          do: Application.put_env(:sanctum, :caller_memo_ttl_ms, original),
          else: Application.delete_env(:sanctum, :caller_memo_ttl_ms)
      end)

      :ok
    end

    test "a hit inside the TTL serves the established context" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert {:ok, %Context{user_id: user_id}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert user_id == ctx.user_id
      refute Arca.Cache.match({:established, :_, :_, :_}) == []
    end

    test "the memo serves no door from another entry: one session through screen and then mcp carries each in turn" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, %Context{via: :screen}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      # The second establish is the memo's, and the memo keeps no door.
      assert [{_key, %Context{via: nil}, _expires_at}] =
               :ets.lookup(
                 Arca.Cache.table_name(),
                 Arca.Cache.Keys.established(instance(), hash, nil)
               )

      assert {:ok, %Context{via: :mcp}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :mcp)

      assert {:ok, %Context{via: :screen}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end

    test "a missing or unknown door raises before the memo or the store is read" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      for opts <- [
            [entry: :loopback],
            [entry: :loopback, via: :tools_call],
            [entry: :loopback, via: nil]
          ] do
        assert_raise ArgumentError, ~r/:via must be one of/, fn ->
          Caller.establish(instance(), session.token, opts)
        end
      end

      assert Arca.Cache.match({:established, :_, :_, :_}) == []
    end

    test "a memo answers only the activation that wrote it: a caller of another activation of the CYFR is not answered its context" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      live = instance()

      assert {:ok, %Context{instance: ^live}} =
               Caller.establish(live, session.token, entry: :loopback, via: :screen)

      # A caller of an ended activation is told to retry, where the open
      # one answers it, and is never signed out.
      other = %{live | activation: Prima.Instance.new_activation()}
      result = Caller.establish(other, session.token, entry: :loopback, via: :screen)

      refute match?({:ok, %Context{instance: ^live}}, result),
             "a caller holding activation #{other.activation} was answered a context of " <>
               "#{live.activation}"

      assert result == {:error, :unavailable}
    end

    test "destroy invalidates the memo: a logged-out session refuses on the next call" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      {:ok, :removed} = Sanctum.Session.destroy(instance(), session.token, :loopback)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end

    test "revoke_all_for_user invalidates every memoized session of the person" do
      {user, _home} = new_user() |> claim!() |> member!()
      user = Map.put(user, :namespace, user.slug)
      s1 = session_for(user)
      s2 = session_for(user)

      assert {:ok, _} = Caller.establish(instance(), s1.token, entry: :loopback, via: :screen)
      assert {:ok, _} = Caller.establish(instance(), s2.token, entry: :loopback, via: :screen)

      assert {:ok, 2} = Sanctum.Session.revoke_all_for_user(instance(), user.user_id)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), s1.token, entry: :loopback, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), s2.token, entry: :loopback, via: :screen)
    end

    test "refusals are never cached" do
      assert {:error, :unauthenticated} =
               Caller.establish(instance(), "cyfr_sess_nope", entry: :loopback, via: :screen)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), "cyfr_sess_nope", entry: :loopback, via: :screen)

      assert Arca.Cache.match({:established, :_, :_, :_}) == []
    end

    test "an invalidation announces the row key, so every member drops what it holds" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      announced!()

      {:ok, :removed} = Session.destroy(instance(), session.token, :loopback)

      # The member that revoked dropped its own copy synchronously; this
      # is what reaches the rest of the cell.
      assert_receive {:caller_invalidated, ^hash}
      assert Arca.Cache.match(Arca.Cache.Keys.match_established(instance(), hash)) == []
    end

    test "hearing an announcement drops this member's memo and makes no second one" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      announced!()

      assert :ok = Caller.drop_memo(instance(), hash)

      assert Arca.Cache.match(Arca.Cache.Keys.match_established(instance(), hash)) == []
      refute_received {:caller_invalidated, _}
    end

    test "a memo no announcement reached is served for its TTL and no longer" do
      # The announcement is the mechanism; the TTL is the bound. A peer
      # whose delivery is lost must not go on serving a revoked authority
      # past it, so the case revokes the row the way a peer would and
      # never delivers anything here.
      Application.put_env(:sanctum, :caller_memo_ttl_ms, 150)

      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      {:ok, :removed} =
        Arca.SessionStorage.delete_session(
          instance(),
          hash,
          Sanctum.private_address(instance())
        )

      # The window the TTL exists to bound: the row is gone and this
      # member has heard nothing.
      assert {:ok, _stale} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      # sleep-ok: the member's memo TTL under test runs out, as the comment above says
      Process.sleep(200)

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end
  end

  describe "the establish memo at the shipped bound and at 0" do
    test "with no setting, the shipped 2 s: a second establish is the memo's, kept no longer than 2 s" do
      Prima.Test.Env.delete_app_env(:sanctum, :caller_memo_ttl_ms)
      on_exit(fn -> Arca.Cache.delete_match({:established, :_, :_, :_}) end)

      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      [{_key, %Context{}, expires_at}] =
        :ets.lookup(Arca.Cache.table_name(), Arca.Cache.Keys.established(instance(), hash, nil))

      left = expires_at - System.monotonic_time(:millisecond)
      assert left > 0 and left < 2_000

      # A row removed below the memo, with no invalidation: the memo answers.
      {:ok, :removed} =
        Arca.SessionStorage.delete_session(
          instance(),
          hash,
          Sanctum.private_address(instance())
        )

      assert {:ok, %Context{user_id: user_id}} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert user_id == ctx.user_id
    end

    test "at 0, the suites' setting, nothing is memoized and every establish reads the store" do
      Prima.Test.Env.put_app_env(:sanctum, :caller_memo_ttl_ms, 0)

      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))
      hash = Session.token_hash(session.token)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert {:ok, _ctx} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      assert Arca.Cache.match(Arca.Cache.Keys.match_established(instance(), hash)) == []

      {:ok, :removed} =
        Arca.SessionStorage.delete_session(
          instance(),
          hash,
          Sanctum.private_address(instance())
        )

      assert {:error, :unauthenticated} =
               Caller.establish(instance(), session.token, entry: :loopback, via: :screen)
    end
  end

  describe "revalidate_session/1" do
    # The stored session says who the caller is; the admission the caller
    # is inside says how the run began, which paired client it came from
    # and which pending confirmation it names. Revalidation rereads the
    # first and must not drop the second.
    @admission [
      origin: :interactive,
      client_id: "cli_revalidation",
      confirmation_id: "conf_revalidation"
    ]

    test "a session's revalidation keeps the origin, the client and the confirmation" do
      {user, _home} = new_user() |> claim!() |> member!()
      session = session_for(Map.put(user, :namespace, user.slug))

      {:ok, established} =
        Caller.establish(instance(), session.token, entry: :loopback, via: :screen)

      for {field, value} <- @admission do
        assert Map.fetch!(established, field) == nil
        held = Map.put(established, field, value)

        assert {:ok, revalidated} = Caller.revalidate_session(held)
        assert Map.fetch!(revalidated, field) == value, "#{field} was lost on revalidation"
      end

      held = struct!(established, @admission)
      assert {:ok, revalidated} = Caller.revalidate_session(held)
      assert Map.take(revalidated, Keyword.keys(@admission)) == Map.new(@admission)
    end

    test "a key's revalidation keeps them too" do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())
      name = "revalidation-#{System.unique_integer([:positive])}"
      {:ok, %{api_key: raw}} = Sanctum.TestContext.create_key(ctx, %{name: name})
      {:ok, key} = Caller.establish(instance(), {:api_key, raw}, via: :mcp)

      held = struct!(key, @admission)
      assert {:ok, revalidated} = Caller.revalidate_session(held)
      assert Map.take(revalidated, Keyword.keys(@admission)) == Map.new(@admission)
    end
  end

  describe "a key whose stored allowlist does not read" do
    # A corrupt allowlist is a corrupt security row, not an absent
    # restriction: the derived source and the retained context both refuse.
    setup do
      ctx = Sanctum.TestContext.issuer!(Sanctum.TestContext.local())
      name = "corrupt-allowlist-#{System.unique_integer([:positive])}"

      {:ok, %{api_key: raw}} =
        Sanctum.TestContext.create_key(ctx, %{
          name: name,
          ip_allowlist: ["192.168.1.0/24"]
        })

      {:ok, key} =
        Caller.establish(instance(), {:api_key, raw}, client_ip: "192.168.1.10", via: :mcp)

      key = %{key | client_ip: "192.168.1.10"}

      claims =
        Map.merge(key.credential_binding, %{user_id: key.user_id, athanor_id: key.athanor_id})

      # Standing while the row reads: both paths admit.
      assert {:ok, _} =
               Caller.derived_standing(instance(), claims,
                 client_ip: "192.168.1.10",
                 entry: :loopback
               )

      assert {:ok, _} = Caller.revalidate_session(key)

      {:ok, name: name, key: key, claims: claims}
    end

    for {label, stored} <- [
          {"not JSON", ~s(["192.168.1.0/24")},
          {"not a list", ~s({"allow": "192.168.1.0/24"})},
          {"not strings", "[1, 2]"},
          {"empty", ""}
        ] do
      test "#{label}: the derived source and the revalidation refuse", %{
        name: name,
        key: key,
        claims: claims
      } do
        stored = unquote(stored)

        Arca.Repo.update_all(from(k in Arca.Schemas.ApiKey, where: k.name == ^name),
          set: [ip_allowlist: stored]
        )

        log =
          capture_log(fn ->
            assert Caller.derived_standing(instance(), claims,
                     client_ip: "192.168.1.10",
                     entry: :loopback
                   ) == {:error, :ip_not_allowed}

            assert Caller.revalidate_session(key) == {:error, :unauthenticated}
          end)

        assert log =~
                 ~r/\[Sanctum\.ApiKey\] stored ip_allowlist is not (valid JSON|a list of strings) \(#{byte_size(stored)} bytes\)/

        if stored != "", do: refute(log =~ stored)
      end
    end
  end

  describe "stands?/1" do
    test "an active person stands; a denied one, an unknown id and no id do not" do
      user = known!(new_user())
      other = known!(new_user())

      assert Caller.stands?(instance(), user.user_id) == {:ok, true}
      assert Caller.stands?(instance(), other.user_id) == {:ok, true}

      {:ok, row} = Sanctum.Tenancy.Users.get(instance(), other.user_id)
      {:ok, _denied} = Sanctum.Tenancy.Users.deny(instance(), row)

      assert Caller.stands?(instance(), other.user_id) == {:ok, false}
      assert Caller.stands?(instance(), user.user_id) == {:ok, true}

      for unknown <- [Prima.UUID7.generate_id(Prima.PersonId.prefix()), "", nil] do
        assert Caller.stands?(instance(), unknown) == {:ok, false}, inspect(unknown)
      end
    end
  end

  # Every `invalidate_hash/1`, as the host's bridge hears it before
  # putting it on the bus.
  defp announced! do
    test = self()
    handler = "caller-invalidated-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:cyfr, :sanctum, :caller, :invalidated],
      fn _event, _measurements, %{hash: hash}, _config ->
        send(test, {:caller_invalidated, hash})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    :ok
  end
end
