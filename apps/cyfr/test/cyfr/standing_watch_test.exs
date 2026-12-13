# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.StandingWatchTest do
  @moduledoc """
  An established-caller memo is a cached authorization decision held in
  each member's own table. Dropping it must reach every member, not only
  the one that revoked — and a delivery that never arrives must not let a
  revoked authority outlive the memo's TTL.

  One VM plays both members: the announcement's trip onto the bus is one
  case, and what a member that hears it does is the other.
  """
  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Sanctum.Context

  setup tags do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!(tags)

    original = Application.get_env(:sanctum, :caller_memo_ttl_ms)
    Application.put_env(:sanctum, :caller_memo_ttl_ms, 60_000)

    on_exit(fn ->
      Arca.Cache.delete_match({:established, :_, :_, :_})

      if original,
        do: Application.put_env(:sanctum, :caller_memo_ttl_ms, original),
        else: Application.delete_env(:sanctum, :caller_memo_ttl_ms)
    end)

    n = System.unique_integer([:positive])

    {:ok, owner} =
      Sanctum.Test.People.linked(%{
        id: "github|https://github.com|standing-#{n}",
        provider: "github",
        email: "standing#{n}@example.com",
        verified: true
      })

    athanor = Sanctum.Test.People.athanor!(owner)

    {:ok, session} =
      Sanctum.TestContext.create_session(%{
        member_ctx(athanor.id, owner.id)
        | provider: "github",
          email: owner.email
      })

    {:ok,
     athanor: athanor,
     session: session,
     hash: Sanctum.Session.token_hash(session.token),
     instance: Arca.Test.SuiteBoot.instance()}
  end

  test "an archive announces the row key on the bus, so a peer hears it", %{
    athanor: athanor,
    session: session,
    hash: hash,
    instance: instance
  } do
    assert {:ok, %Context{}} =
             Sanctum.Caller.establish(instance, session.token, entry: :loopback, via: :screen)

    Cyfr.Bus.subscribe_global(instance, Cyfr.Bus.caller_invalidated_global())

    assert %{status: "archived"} = Sanctum.TestContext.archive!(athanor.id)

    assert_receive %Cyfr.Bus.CallerInvalidated{session_key: ^hash}, 5_000
  end

  test "an athanor archived on another member refuses a caller this one had cached", %{
    athanor: athanor,
    session: session,
    hash: hash,
    instance: instance
  } do
    assert {:ok, %Context{athanor_id: cached} = ctx} =
             Sanctum.Caller.establish(instance, session.token, entry: :loopback, via: :screen)

    assert cached == athanor.id

    # Member A archives. This VM is also member A, so it drops its own
    # copy; putting it back is what member B's table still holds, having
    # heard nothing yet.
    # The watch has heard member A's own announcement before the copy goes
    # back, so it is not that drop which empties the planted memo.
    assert %{status: "archived"} = Sanctum.TestContext.archive!(athanor.id)
    :sys.get_state(Cyfr.StandingWatch)
    Arca.Cache.put(Arca.Cache.Keys.established(instance, hash, nil), ctx, 60_000)

    assert {:ok, %Context{athanor_id: ^cached}} =
             Sanctum.Caller.establish(instance, session.token, entry: :loopback, via: :screen),
           "the memo under test is not the one a cached caller is served from"

    # The announcement arrives.
    Cyfr.Bus.broadcast_global(
      instance,
      Cyfr.Bus.caller_invalidated_global(),
      Cyfr.Bus.CallerInvalidated.new(hash)
    )

    assert :ok =
             wait_until(
               fn ->
                 Arca.Cache.match(Arca.Cache.Keys.match_established(instance, hash)) == []
               end,
               5_000
             )

    refute match?(
             {:ok, %Context{athanor_id: ^cached}},
             Sanctum.Caller.establish(instance, session.token, entry: :loopback, via: :screen)
           )
  end

  @tag :tmp_dir
  test "another CYFR's close beside this one leaves this one's announcements heard", %{
    session: session,
    hash: hash,
    instance: instance,
    tmp_dir: dir
  } do
    other = %{
      Cyfr.RuntimeConfig.instance_description()
      | id: Prima.Instance.new_id(),
        database: Path.join(dir, "cyfr.db"),
        storage: {:local, dir},
        addresses: %{private: "http://other.localhost:4000", browser: nil}
    }

    on_exit(fn -> close(other.id) end)
    assert {:ok, %Prima.Instance{}} = Cyfr.Instances.open(other)

    # Its owner publishes `:closed` before its stop returns; the watch has
    # handled it once it answers.
    close(other.id)
    :sys.get_state(Cyfr.StandingWatch)

    assert {:ok, %Context{} = ctx} =
             Sanctum.Caller.establish(instance, session.token, entry: :loopback, via: :screen)

    Arca.Cache.put(Arca.Cache.Keys.established(instance, hash, nil), ctx, 60_000)

    Cyfr.Bus.broadcast_global(
      instance,
      Cyfr.Bus.caller_invalidated_global(),
      Cyfr.Bus.CallerInvalidated.new(hash)
    )

    assert :ok =
             wait_until(
               fn ->
                 Arca.Cache.match(Arca.Cache.Keys.match_established(instance, hash)) == []
               end,
               5_000
             )
  end

  defp close(id) do
    case Cyfr.Instances.Registry.lookup({:owner, id}) do
      {:ok, owner, _footprint} ->
        :ok = DynamicSupervisor.terminate_child(Cyfr.Instances.Supervisor, owner)

      :error ->
        :ok
    end
  end

  defp member_ctx(athanor_id, user_id) do
    Context.build(
      instance: Arca.Test.SuiteBoot.instance(),
      user_id: user_id,
      athanor_id: athanor_id,
      permissions: [:*],
      scope: :athanor,
      auth_method: :session,
      authenticated: true,
      via: :screen
    )
  end
end
