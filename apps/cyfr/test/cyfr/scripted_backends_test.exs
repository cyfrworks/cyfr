# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Cyfr.Test.ScriptedBackendsTest do
  @moduledoc """
  The scripted backends service lapses an owner at its lease's end, as
  Prima.LocusBackends' text says the backends role does: once the lease its
  sync set has run out, the owner stays routed, its session messages and a
  sync at its version are refused `lapsed`, a renewal answers it unknown
  and a status names it `draining`, until a sync at another version, a
  release, a reconcile that does not keep it or its disk's removal retires
  it. A close asks for no owner: it ends only the lifetime it names, at the
  version that signed it. A client that went on using an owner whose lease
  it let run out is refused here as the service refuses it.
  """

  use ExUnit.Case, async: false

  alias Cyfr.Test.ScriptedBackends, as: Scripted
  alias Prima.LocusBackends, as: Wire

  @owner %{athanor: "ath_scripted_lapse", server: "srv_scripted_lapse", generation: 1, epoch: 1}
  @boot "bb_first"
  @lease_ms 300
  # A session id of the wire's form that no open answered.
  @session "ss_" <> String.duplicate("0", 32)
  @home "vlt_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b"

  setup do
    root = :crypto.strong_rand_bytes(32)
    fake = Scripted.start(self(), root)
    %{fake: fake, root: root}
  end

  test "a lapsed owner stays routed: a renewal finds it unknown, its session messages and a sync at its version are lapsed, a status names it draining, and a release retires it",
       %{fake: fake, root: root} do
    assert %{status: 200} = control(fake, root, 1, sync(root))
    assert %{status: 200, body: %{"status" => "running"}} = open(fake, root, "before")
    lapse!(fake)

    assert %{status: 200, body: %{"renewed" => [], "unknown" => [_]}} =
             control(fake, root, 2, %{type: :renew, lease_ms: @lease_ms, owners: [entry()]})

    for message <- [
          open_message(),
          %{type: :send, owner: owner(), e: 1, session: @session, lines: ["{}"]},
          %{type: :recv, owner: owner(), e: 1, session: @session, after: 0, max_wait_ms: 0}
        ] do
      assert %{status: 409, body: %{"error" => "lapsed"}} = session(fake, root, message),
             "#{message.type} was answered for a lapsed owner"
    end

    assert %{status: 409, body: %{"error" => "lapsed"}} = control(fake, root, 3, sync(root))

    assert %{status: 200, body: %{"owners" => [%{"state" => "draining", "lease_ms_left" => 0}]}} =
             control(fake, root, 4, %{type: :status, owners: [owner()]})

    assert %{status: 200, body: %{"released" => [_]}} =
             control(fake, root, 5, %{type: :release, owners: [entry()]})

    assert %{status: 200, body: %{"owners" => []}} =
             control(fake, root, 6, %{type: :status, owners: [owner()]})

    assert %{status: 409, body: %{"error" => "unknown_owner"}} = open(fake, root, "released")
    assert %{status: 200} = control(fake, root, 7, sync(root))
    assert %{status: 200, body: %{"status" => "running"}} = open(fake, root, "again")
  end

  # The other three that retire a lapsed owner: a sync at another version
  # admits that version, and a reconcile that does not keep the owner, or
  # its disk's removal, leaves none; a reconcile that keeps it leaves it
  # lapsed.
  test "a sync at another version, a reconcile that does not keep it and its disk's removal retire a lapsed owner; a reconcile that keeps it does not",
       %{fake: fake, root: root} do
    assert %{status: 200} = control(fake, root, 1, sync(root))
    lapse!(fake)

    assert %{status: 200, body: %{"released" => []}} =
             control(fake, root, 2, %{type: :reconcile, keep: [entry()]})

    assert %{status: 409, body: %{"error" => "lapsed"}} = control(fake, root, 3, sync(root))
    assert %{status: 200} = control(fake, root, 4, sync(root, 2))
    assert %{status: 200, body: %{"status" => "running"}} = open(fake, root, "next", 2)

    # A reconcile answers the owner it retired; a removal answers its disk.
    retired = %{"athanor" => @owner.athanor, "server" => @owner.server, "g" => 1, "e" => 2}

    for {seq, retire, released} <- [
          {5, %{type: :reconcile, keep: []}, [retired]},
          {8, %{type: :remove_disk, athanor: @owner.athanor}, nil}
        ] do
      lapse!(fake)
      assert %{status: 200, body: answer} = control(fake, root, seq, retire)
      assert answer["released"] == released

      assert %{status: 200, body: %{"owners" => []}} =
               control(fake, root, seq + 1, %{type: :status, owners: [owner()]})

      assert %{status: 200} = control(fake, root, seq + 2, sync(root, 2))
    end
  end

  # A lapsed owner is held to the sync's ordered rules before its lapse:
  # a lower version is stale, another definition at its version a
  # conflict, and only the same one lapsed; none of them retires it.
  for {refused, asked} <- [
        {"stale_epoch", "below its version"},
        {"conflict", "at its version defining other programs"},
        {"lapsed", "at its version defining the same programs"}
      ] do
    @tag refused: refused
    test "a sync over a lapsed owner #{asked} is #{refused}", ctx do
      %{fake: fake, root: root, refused: refused} = ctx
      assert %{status: 200} = control(fake, root, 1, sync(root, 2))
      lapse!(fake)
      routed = sync(root, 2)

      message =
        case refused do
          "stale_epoch" -> sync(root, 1)
          "conflict" -> %{routed | programs: Enum.map(routed.programs, &%{&1 | command: "tee"})}
          "lapsed" -> routed
        end

      assert %{status: 409, body: %{"error" => ^refused}} = control(fake, root, 2, message)

      assert %{status: 200, body: %{"owners" => [%{"e" => 2, "state" => "draining"}]}} =
               control(fake, root, 3, %{type: :status, owners: [owner()]})
    end
  end

  test "a gone owner's session is closed by its opener's proof, and by no other version's", %{
    fake: fake,
    root: root
  } do
    assert %{status: 200} = control(fake, root, 1, sync(root))
    late = %{open_message() | key: "late-close"}
    assert %{status: 200, body: %{"session" => _id}} = session(fake, root, late)
    lapse!(fake)

    assert %{status: 200, body: %{"owners" => [%{"state" => "draining"}]}} =
             control(fake, root, 2, %{type: :status, owners: [owner()]})

    assert %{status: 200, body: %{"status" => "closed"}} = close(fake, root, late)

    assert %{status: 200, body: %{"released" => [_]}} =
             control(fake, root, 3, %{type: :release, owners: [entry()]})

    assert %{status: 200} = control(fake, root, 4, sync(root))
    following = %{open_message() | key: "next"}
    assert %{status: 200, body: %{"session" => next}} = session(fake, root, following)
    assert %{status: 200} = close(fake, root, following, %{@owner | epoch: 2})
    assert %{^next => %{running: true}} = Scripted.sessions(fake, @owner.server)
  end

  for ending <- [:exit, :close, :retire, :lapse] do
    @tag :send_end_race
    @tag ending: ending
    test "a session's #{ending} stands when an in-flight line resumes", ctx do
      %{fake: fake, root: root, ending: ending} = ctx
      message = sync(root)

      message = %{
        message
        | lease_ms: if(ending == :lapse, do: @lease_ms, else: 30_000),
          programs: Enum.map(message.programs, &%{&1 | home: :kept})
      }

      assert %{status: 200} = control(fake, root, 1, message)
      open = Map.put(open_message(), :home_id, @home)
      assert %{status: 200, body: %{"session" => id}} = session(fake, root, open)

      # The send is held in the service before it reads or writes the
      # session, so it is in flight when the session ends, and resumes
      # only once the end has been answered.
      Scripted.hold(fake, "send", 60_000)

      sending =
        Task.async(fn ->
          session(
            fake,
            root,
            %{
              type: :send,
              owner: owner(),
              e: 1,
              session: id,
              lines: [Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "ping"})]
            },
            receive_timeout: 60_000
          )
        end)

      assert_receive {:held, "send", held}, 2_000

      case ending do
        :exit ->
          Scripted.end_sessions(fake, @owner.server, 0)

        :close ->
          assert %{status: 200, body: %{"status" => "closed"}} = close(fake, root, open)

        :retire ->
          assert %{status: 200} =
                   control(fake, root, 2, %{
                     type: :home,
                     op: :retire,
                     athanor: @owner.athanor,
                     home_id: @home
                   })

        :lapse ->
          lapse!(fake)

          assert %{status: 200, body: %{"owners" => [%{"state" => "draining"}]}} =
                   control(fake, root, 2, %{type: :status, owners: [owner()]})
      end

      # The line finds the session ended: its program takes nothing of it.
      send(held, :go)
      assert %{status: 200, body: %{"status" => "ended"}} = Task.await(sending, 10_000)
      refute_received {:invoke, "ping", _fields}

      # What a caller can read of the session holds nothing of that line.
      # A lapsed owner's session is read no more, so there the answer
      # above is the only witness; a release retires the owner, and a sync
      # admits it again.
      if ending == :lapse do
        assert %{status: 409, body: %{"error" => "lapsed"}} =
                 session(fake, root, %{
                   type: :recv,
                   owner: owner(),
                   e: 1,
                   session: id,
                   after: 0,
                   max_wait_ms: 0
                 })

        assert %{status: 200} = control(fake, root, 3, %{type: :release, owners: [entry()]})
        assert %{status: 200} = control(fake, root, 4, sync(root))
      else
        assert %{status: 200, body: %{"running" => false} = received} =
                 session(fake, root, %{
                   type: :recv,
                   owner: owner(),
                   e: 1,
                   session: id,
                   after: 0,
                   max_wait_ms: 0
                 })

        assert received["lines"] == []
        if ending == :exit, do: assert(received["exit_code"] == 0)
      end

      assert %{status: 409, body: %{"error" => "lifetime_over"}} = session(fake, root, open)

      assert %{status: 200, body: %{"session" => fresh, "resumed" => false}} =
               session(fake, root, %{open | lifetime: open_message().lifetime})

      assert fresh != id
    end
  end

  defp owner, do: Map.take(@owner, [:athanor, :server])
  defp entry, do: Map.put(owner(), :e, 1)

  # Until the lease the sync set has run out on the service's own clock.
  defp lapse!(fake) do
    Prima.Test.Wait.wait_until(
      fn ->
        Agent.get(fake.agent, & &1.leases[{@owner.athanor, @owner.server}]) <=
          System.monotonic_time(:millisecond)
      end,
      5_000
    )
  end

  defp sync(root, epoch \\ 1) do
    {:ok, sealed} =
      Wire.seal(
        Wire.seal_key(root),
        %{@owner | epoch: epoch},
        @boot,
        Jason.encode!(%{"cat" => %{}})
      )

    %{
      type: :sync,
      owner: owner(),
      e: epoch,
      lease_ms: @lease_ms,
      idle_ms: 60_000,
      sealed: sealed,
      programs: [%{name: "cat", command: "cat", env_names: [], home: :scratch}]
    }
  end

  defp open_message,
    do: %{
      type: :open,
      owner: owner(),
      e: 1,
      program: "cat",
      key: "key",
      mode: :run,
      lifetime: Wire.new_lifetime(@boot, :crypto.strong_rand_bytes(16)),
      argv: []
    }

  defp open(fake, root, nonce, epoch \\ 1) do
    {:ok, body} = Wire.encode_session(%{open_message() | key: "key-#{nonce}", e: epoch})
    invoke(fake, root, :session, %{@owner | epoch: epoch}, body)
  end

  defp close(fake, root, opened, opener \\ @owner) do
    named = Map.take(opened, [:program, :home_id, :key, :mode, :lifetime])
    {:ok, body} = Wire.encode_close(Map.merge(named, %{owner: owner(), e: opener.epoch}))
    invoke(fake, root, :close, opener, body)
  end

  defp session(fake, root, message, options \\ []) do
    {:ok, body} = Wire.encode_session(message)
    invoke(fake, root, :session, @owner, body, options)
  end

  defp invoke(fake, root, operation, signer, body, options \\ []) do
    {:ok, key} = Wire.owner_key(root, signer)
    nonce = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

    {:ok, header} =
      Wire.invoke_header(
        key,
        Map.merge(signer, %{boot: @boot, ts: System.os_time(:millisecond), nonce: nonce}),
        body
      )

    Req.post!(
      fake.url <> Wire.route(operation),
      [body: body, headers: [{Wire.auth_header(), header}], retry: false] ++ options
    )
  end

  defp control(fake, root, sequence, message) do
    {:ok, body} = Wire.encode_control(message)

    fields = %{
      generation: 1,
      seq: sequence,
      cyfr_boot: "cyfr_scripted",
      boot: @boot,
      ts: System.os_time(:millisecond)
    }

    {:ok, header} = Wire.control_header(Wire.control_key(root), fields, body)

    Req.post!(fake.url <> Wire.route(:control),
      body: body,
      headers: [{Wire.auth_header(), header}],
      retry: false
    )
  end
end
