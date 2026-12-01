# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.KeeperVectorsTest do
  @moduledoc """
  `Locus.Keeper`, the one client of cyfr-locus, against the keeper's
  shared vectors (`tests/fixtures/keeper_protocol.json`, which cyfr-locus
  reproduces), the test process holding the keeper's end of the channel,
  replying with the vectors' own lines and dialling as a spawn's relay
  with the vectors' frames.

  Every spawn names the vectors' place, made before it with their `place`
  request, byte for byte, and answered with their `placed`, the bound its
  spawn will have; a place the keeper refuses is its caller's refusal,
  one refused for room with what held the pool; and a `give_way`, which
  cyfr-locus asks of the floor's role alone, and an `assigned`, which
  answers an assign only that role sends, are ignored. A measure is the
  vectors' request naming its place, answered with the reading, whose the
  place is and its age; a reply settles only the measure it names, never
  a later caller's or one that stopped waiting, and the release of the
  place's spawn settles none.

  A long-lived spawn: every reply category the vectors hold is one this
  module hears, and every reply the vectors hold reaches its owner, or
  the caller that asked, as the event it means; a control or relay frame
  from its relay releases it; and an attach frame of the wrong shape is
  closed, the token still the spawn's.
  """

  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Locus.Keeper
  alias Locus.Test.FakeKeeper

  # Read as this module compiles, so a checkout without the file fails
  # here, naming it, rather than running without the vectors.
  @vectors Path.expand("../../../../tests/fixtures/keeper_protocol.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  # The reply categories this module's tests exercise: a category the
  # vectors gain fails here until a test hears it.
  @reply_categories [
    {"placed", nil},
    {"assigned", nil},
    {"error", "bad_request"},
    {"spawned", nil},
    {"error", "capacity"},
    {"error", "memory_unavailable"},
    {"error", "no_memory"},
    {"error", "hosts_unresolved"},
    {"error", "guard_unavailable"},
    {"error", "unknown_spawn"},
    {"error", :made},
    {"exited", :status},
    {"exited", :signal},
    {"exited", :cap},
    {"exited", :machine},
    {"exited", :either},
    {"error", "unmeasured"},
    {"measured", nil},
    {"released", nil},
    {"pool", nil},
    {"give_way", nil},
    {"reported", nil}
  ]

  setup do
    {peer, channel} = channel_pair()
    attach_dir = FakeKeeper.short_tmp_dir()
    {:ok, client} = Keeper.start_link(channel: channel, attach_dir: attach_dir, name: nil)
    Process.unlink(client)
    :ok = :socket.setopt(channel, {:otp, :controlling_process}, client)
    Process.put(:peer_buffer, "")

    on_exit(fn ->
      Process.exit(client, :kill)
      File.rm_rf!(attach_dir)
    end)

    {:ok, v: @vectors, peer: peer, name: client, client: client}
  end

  # The vectors' place `pl-1`, which their spawns name, made for this
  # process before each spawn: the request is theirs, byte for byte, and
  # answered with their `placed`.
  defp place!(peer, name) do
    vector =
      Enum.find(@vectors["valid_requests"], &(&1["type"] == "place" and &1["id"] == "pl-1"))

    whose = %{kind: vector["kind"], athanor: vector["athanor"], subject: vector["subject"]}
    owner = self()
    task = Task.async(fn -> Keeper.place(name, vector["id"], whose, owner) end)
    assert next_line(peer) == Jason.encode!(vector) <> "\n"
    placed = reply(@vectors, "placed")
    send_reply(peer, placed)
    assert Task.await(task, 5_000) == {:ok, placed["memory_bytes"]}
  end

  test "every reply category the vectors hold is one this module hears" do
    categories =
      @vectors["replies"]
      |> Enum.map(fn
        %{"type" => "error", "id" => _id, "spawn_id" => _spawn_id} -> {"error", :made}
        %{"type" => "error", "code" => code} -> {"error", code}
        %{"type" => "exited", "memory" => "cap"} -> {"exited", :cap}
        %{"type" => "exited", "memory" => "machine"} -> {"exited", :machine}
        %{"type" => "exited", "memory" => "either"} -> {"exited", :either}
        %{"type" => "exited", "signal" => nil} -> {"exited", :status}
        %{"type" => "exited"} -> {"exited", :signal}
        %{"type" => type} -> {type, nil}
      end)
      |> Enum.uniq()
      |> Enum.sort()

    assert categories == Enum.sort(@reply_categories)
  end

  test "an attach frame of the wrong shape is closed", %{client: client} do
    path = :sys.get_state(client).attach_path
    token = String.duplicate("ab", 32)

    for bytes <- [<<1, 64::32>> <> token, <<3, 64::32>> <> String.upcase(token)] do
      {:ok, conn} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
      :ok = :gen_tcp.send(conn, bytes)
      assert {:error, :closed} = :gen_tcp.recv(conn, 0, 5_000)
    end
  end

  test "a long-lived spawn's relay that sends a control or relay frame is at fault and released",
       %{v: v, peer: peer, name: name, client: client} do
    for bytes <- [encoded(hd(v["control_frames"])), <<5, 0::32>>] do
      place!(peer, name)

      # The keeper's side answers the spawn while this process, the
      # spawn's owner, waits for its handle.
      keeper =
        Task.async(fn ->
          request = next_request(peer)
          spawned = v |> reply("spawned") |> Map.put("id", request["id"])
          send_reply(peer, spawned)
          {request, spawned}
        end)

      assert {:ok, %{ref: ref}} =
               Keeper.spawn(name, %{
                 argv: ["/bin/true"],
                 env: %{},
                 place: "pl-1",
                 pool: "backends"
               })

      {request, spawned} = Task.await(keeper, 10_000)

      conn = attach(v, :sys.get_state(client).attach_path, request["attach"]["token"])
      assert_receive {Keeper, ^ref, :attached}, 5_000
      :ok = :gen_tcp.send(conn, bytes)

      assert {:error, :closed} = :gen_tcp.recv(conn, 0, 5_000)
      release = next_request(peer)
      assert %{"type" => "release", "grace_ms" => 0} = release
      assert release["spawn_id"] == spawned["spawn_id"]
      send_reply(peer, reply(v, "released"))
      assert_receive {Keeper, ^ref, :released}, 5_000
    end
  end

  test "a measure is the vectors' request naming its place, its reply the reading with whose the place is and its age, and no reading is never a zero",
       %{v: v, peer: peer, name: name} do
    vector = Enum.find(v["valid_requests"], &(&1["type"] == "measure"))

    for {answer, read} <- [
          {reply(v, "measured", &(&1["kind"] == "program")),
           {:ok,
            %{
              kind: "program",
              athanor: "ath_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b",
              subject: "mcp_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1c",
              bytes: 268_435_456,
              lesser: false,
              age_ms: 412
            }}},
          # A place of no athanor or subject is read as having none.
          {reply(v, "measured", &(&1["kind"] == "warm")),
           {:ok,
            %{
              kind: "warm",
              athanor: nil,
              subject: nil,
              bytes: 201_326_592,
              lesser: true,
              age_ms: 0
            }}},
          # An athanor of any id the other Locus wires take.
          {reply(v, "measured", &(&1["athanor"] == "family@example")),
           {:ok,
            %{
              kind: "build",
              athanor: "family@example",
              subject: nil,
              bytes: 1_048_576,
              lesser: false,
              age_ms: 3
            }}},
          {reply(v, "error", &(&1["code"] == "unmeasured")), {:error, {:refused, "unmeasured"}}}
        ] do
      task = Task.async(fn -> Keeper.measure(name, vector["place"]) end)
      asked = next_request(peer)
      assert asked == %{vector | "id" => asked["id"]}
      send_reply(peer, answering(asked, answer))
      assert Task.await(task, 5_000) == read
    end
  end

  test "a report is the vectors' request after its rev, answered with the role's report under its own id",
       %{v: v, peer: peer, name: name} do
    for vector <- Enum.filter(v["valid_requests"], &(&1["type"] == "report")),
        answer <- Enum.filter(v["replies"], &(&1["type"] == "reported")) do
      task = Task.async(fn -> Keeper.report(name, vector["after"]) end)
      asked = next_request(peer)
      assert asked == %{vector | "id" => asked["id"]}
      send_reply(peer, answering(asked, answer))

      assert {:ok, report} = Task.await(task, 5_000)
      assert {:ok, report} == Prima.LocusPool.read_report(answer["report"])
    end

    # A refusal is its caller's, and a reply naming another id settles nothing.
    task = Task.async(fn -> Keeper.report(name, 0) end)
    asked = next_request(peer)
    send_reply(peer, %{answering(asked, reply(v, "reported")) | "id" => "report-0"})
    assert Task.yield(task, 200) == nil

    send_reply(peer, %{"v" => 10, "type" => "error", "id" => asked["id"], "code" => "bad_request"})

    assert Task.await(task, 5_000) == {:error, {:refused, "bad_request"}}
  end

  test "a reply settles only the measurement it answers, however late or out of order it comes",
       %{v: v, peer: peer, name: name} do
    reading = reply(v, "measured", &(&1["kind"] == "program"))

    read =
      %{kind: "program", athanor: reading["athanor"], subject: reading["subject"]}
      |> Map.merge(%{lesser: false, age_ms: reading["age_ms"]})

    # The first caller stops waiting before its reading is in, and lives on.
    test = self()

    waiter =
      spawn_link(fn ->
        {:timeout, _call} = catch_exit(GenServer.call(name, {:measure, "pl-1"}, 100))
        send(test, :stopped_waiting)

        receive do
          :report -> send(test, {:mailbox, Process.info(self(), :messages)})
        end
      end)

    late = next_request(peer)
    assert_receive :stopped_waiting, 5_000

    second = Task.async(fn -> Keeper.measure(name, "pl-1") end)
    asked = next_request(peer)
    send_reply(peer, %{answering(late, reading) | "bytes" => 4_096})
    send_reply(peer, %{answering(asked, reading) | "bytes" => 8_192})
    assert Task.await(second, 5_000) == {:ok, Map.put(read, :bytes, 8_192)}

    # The late reply reached no one: neither the second caller nor the
    # first, which stopped waiting for it.
    send(waiter, :report)
    assert_receive {:mailbox, {:messages, []}}, 5_000

    # Two waiting at once, answered in the other order.
    third = Task.async(fn -> Keeper.measure(name, "pl-1") end)
    third_asked = next_request(peer)
    fourth = Task.async(fn -> Keeper.measure(name, "pl-1") end)
    fourth_asked = next_request(peer)
    send_reply(peer, %{answering(fourth_asked, reading) | "bytes" => 16_384})
    send_reply(peer, %{answering(third_asked, reading) | "bytes" => 12_288})

    assert {Task.await(third, 5_000), Task.await(fourth, 5_000)} ==
             {{:ok, Map.put(read, :bytes, 12_288)}, {:ok, Map.put(read, :bytes, 16_384)}}
  end

  test "a measure is settled by its own reply alone: the release of the place's spawn settles none",
       %{v: v, peer: peer, name: name} do
    %{ref: ref} = long_lived!(v, peer, name)
    task = Task.async(fn -> Keeper.measure(name, "pl-1") end)
    asked = next_request(peer)

    send_reply(peer, reply(v, "released"))
    assert_receive {Keeper, ^ref, :released}, 5_000
    assert Task.yield(task, 200) == nil

    send_reply(peer, answering(asked, reply(v, "error", &(&1["code"] == "unmeasured"))))
    assert Task.await(task, 5_000) == {:error, {:refused, "unmeasured"}}
  end

  test "a measured of no bytes is refused as no reading, and settles no measurement",
       %{v: v, peer: peer, name: name} do
    reading = reply(v, "measured")

    log =
      capture_log(fn ->
        task = Task.async(fn -> Keeper.measure(name, "pl-1") end)
        asked = next_request(peer)
        send_reply(peer, %{answering(asked, reading) | "bytes" => 0})
        send_reply(peer, answering(asked, reply(v, "error", &(&1["code"] == "unmeasured"))))
        assert Task.await(task, 5_000) == {:error, {:refused, "unmeasured"}}
      end)

    assert log =~ "invalid_field"
  end

  # A long-lived spawn the vectors' `spawned` answered, its owner this test.
  defp long_lived!(v, peer, name) do
    place!(peer, name)

    keeper =
      Task.async(fn ->
        request = next_request(peer)
        send_reply(peer, v |> reply("spawned") |> Map.put("id", request["id"]))
      end)

    assert {:ok, handle} =
             Keeper.spawn(name, %{
               argv: ["/bin/true"],
               env: %{},
               place: "pl-1",
               pool: "backends"
             })

    Task.await(keeper, 10_000)
    handle
  end

  # The vectors' reply as the keeper answers `request` with it: named as the
  # request is named.
  defp answering(request, reply),
    do: Map.merge(reply, Map.take(request, Map.keys(reply) -- ~w(v type)))

  # A fresh client and its peer, for a case that leaves its client's state
  # behind.
  defp fresh_client! do
    {peer, channel} = channel_pair()
    attach_dir = FakeKeeper.short_tmp_dir()
    {:ok, client} = Keeper.start_link(channel: channel, attach_dir: attach_dir, name: nil)
    Process.unlink(client)
    :ok = :socket.setopt(channel, {:otp, :controlling_process}, client)
    Process.put(:peer_buffer, "")

    on_exit(fn ->
      Process.exit(client, :kill)
      File.rm_rf!(attach_dir)
    end)

    {peer, client}
  end

  # A long-lived spawn of the vectors' place asked for while the keeper's
  # side answers its request with `reply`: the spawn's answer.
  defp answered_spawn(peer, name, reply) do
    place!(peer, name)

    keeper =
      Task.async(fn -> send_reply(peer, %{reply | "id" => next_request(peer)["id"]}) end)

    answer =
      Keeper.spawn(name, %{argv: ["/bin/true"], env: %{}, place: "pl-1", pool: "backends"})

    Task.await(keeper, 10_000)
    answer
  end

  test "every reply the vectors hold reaches a long-lived spawn's owner, or the caller that asked, as the event it means",
       %{v: v} do
    for vector <- v["replies"] do
      {peer, name} = fresh_client!()

      case vector do
        # A place's answer reaches the process that asked for it, and no
        # spawn's owner: `placed` is `place!/2`'s, and a refusal its code.
        %{"type" => "placed"} ->
          place!(peer, name)

        # A place refused for room reaches its caller with what held the
        # pool, as the protocol reads it.
        %{"type" => "error", "id" => place, "code" => "no_memory", "held" => held} ->
          task = Task.async(fn -> Keeper.place(name, place, %{kind: "build"}, self()) end)
          assert %{"type" => "place", "id" => ^place} = next_request(peer)
          send_reply(peer, vector)

          mine =
            for holding <- held["mine"],
                do: %{kind: holding["kind"], subject: holding["subject"], bytes: holding["bytes"]}

          assert Task.await(task, 5_000) ==
                   {:error,
                    {:no_memory,
                     %{
                       need: held["need"],
                       free: held["free"],
                       mine: mine,
                       others_bytes: held["others_bytes"]
                     }}}

        # The keeper's ask to give way, which it sends the floor's role
        # alone, is ignored here: the next reply is still heard.
        %{"type" => "give_way"} ->
          send_reply(peer, vector)
          place!(peer, name)

        %{"type" => "error", "id" => "pl-1", "code" => code} ->
          task = Task.async(fn -> Keeper.place(name, "pl-1", %{kind: "program"}, self()) end)
          assert %{"type" => "place", "id" => "pl-1"} = next_request(peer)
          send_reply(peer, vector)
          assert Task.await(task, 5_000) == {:error, {:refused, code}}

        %{"type" => "spawned", "spawn_id" => spawn_id, "uid" => uid, "pid" => pid} ->
          assert {:ok, %{spawn_id: ^spawn_id, uid: ^uid, pid: ^pid}} =
                   answered_spawn(peer, name, vector)

        # An assign's answer, which only the floor's role asks for, is
        # ignored here: the next reply is still heard.
        %{"type" => "assigned"} ->
          send_reply(peer, vector)
          place!(peer, name)

        # A reading or a report reaches the caller that asked for it: a
        # spawn's owner hears nothing of one.
        %{"type" => type} when type in ["measured", "reported"] ->
          %{ref: ref} = long_lived!(v, peer, name)
          send_reply(peer, vector)
          send_reply(peer, reply(v, "released"))
          assert_receive {Keeper, ^ref, event}, 5_000
          assert event == :released

        # A spawn refused after the keeper made it: its caller is answered
        # the refusal at once, with the handle its release follows on, and
        # its owner hears that release only at the keeper's word.
        %{"type" => "error", "id" => _id, "spawn_id" => spawn_id, "code" => code} ->
          assert {:error, {:refused, ^code, %{ref: ref, spawn_id: ^spawn_id}}} =
                   answered_spawn(peer, name, vector)

          send_reply(peer, %{reply(v, "released") | "spawn_id" => spawn_id})
          assert_receive {Keeper, ^ref, :released}, 5_000

        %{"type" => "error", "id" => _id, "code" => code} ->
          assert answered_spawn(peer, name, vector) == {:error, {:refused, code}}

        %{"type" => "error", "spawn_id" => spawn_id, "code" => "unknown_spawn"} ->
          %{ref: ref, spawn_id: ^spawn_id} = long_lived!(v, peer, name)
          send_reply(peer, vector)
          assert_receive {Keeper, ^ref, :released}, 5_000

        %{"type" => "exited", "spawn_id" => spawn_id, "memory" => spelled} ->
          memory =
            Map.fetch!(
              %{nil => nil, "cap" => :cap, "machine" => :machine, "either" => :either},
              spelled
            )

          %{ref: ref, spawn_id: ^spawn_id} = long_lived!(v, peer, name)
          send_reply(peer, vector)
          {code, signal} = {vector["code"], vector["signal"]}
          assert_receive {Keeper, ^ref, {:exited, ^code, ^signal, ^memory}}, 5_000

        %{"type" => "released", "spawn_id" => spawn_id} ->
          %{ref: ref, spawn_id: ^spawn_id} = long_lived!(v, peer, name)
          send_reply(peer, vector)
          assert_receive {Keeper, ^ref, :released}, 5_000

        %{"type" => "pool"} ->
          task = Task.async(fn -> Keeper.pool_stats(name, vector["pool"]) end)
          pool = vector["pool"]
          assert %{"type" => "pool", "pool" => ^pool, "id" => id} = next_request(peer)
          send_reply(peer, %{vector | "id" => id})
          assert {:ok, stats} = Task.await(task, 5_000)

          assert {stats.size, stats.free, stats.quarantined} ==
                   {vector["size"], vector["free"], vector["quarantined"]}

        other ->
          flunk("no case for the reply #{inspect(other)}")
      end
    end
  end

  test "an attach frame of the wrong shape is closed, a long-lived spawn's token still its own",
       %{v: v, peer: peer, name: name, client: client} do
    place!(peer, name)

    keeper =
      Task.async(fn ->
        request = next_request(peer)
        send_reply(peer, v |> reply("spawned") |> Map.put("id", request["id"]))
        request
      end)

    assert {:ok, %{ref: ref}} =
             Keeper.spawn(name, %{argv: ["/bin/true"], env: %{}, place: "pl-1", pool: "backends"})

    request = Task.await(keeper, 10_000)
    path = :sys.get_state(client).attach_path
    token = request["attach"]["token"]

    for bytes <- [<<1, 64::32>> <> token, <<3, 64::32>> <> String.upcase(token)] do
      {:ok, conn} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
      :ok = :gen_tcp.send(conn, bytes)
      assert {:error, :closed} = :gen_tcp.recv(conn, 0, 5_000)
    end

    refute_received {Keeper, ^ref, :attached}

    # The token is still the spawn's: its relay attaches.
    conn = attach(v, path, token)
    assert_receive {Keeper, ^ref, :attached}, 5_000
    :gen_tcp.close(conn)
  end

  # ————— the far end of the channel —————

  # A connected pair of `:socket`s: the peer's end, held by the test
  # process, and the client's, handed to `Locus.Keeper`.
  defp channel_pair do
    dir = FakeKeeper.short_tmp_dir()
    path = Path.join(dir, "channel.sock")
    {:ok, listener} = :socket.open(:local, :stream)
    :ok = :socket.bind(listener, %{family: :local, path: path})
    :ok = :socket.listen(listener)
    {:ok, client} = :socket.open(:local, :stream)
    :ok = :socket.connect(client, %{family: :local, path: path})
    {:ok, ours} = :socket.accept(listener)
    :socket.close(listener)
    File.rm_rf!(dir)
    {ours, client}
  end

  # The next line the client wrote, raw, with its newline; bytes past it
  # wait in the process dictionary for the next call.
  defp next_line(peer) do
    case String.split(Process.get(:peer_buffer, ""), "\n", parts: 2) do
      [line, rest] ->
        Process.put(:peer_buffer, rest)
        line <> "\n"

      [partial] ->
        {:ok, data} = :socket.recv(peer, 0, 5_000)
        Process.put(:peer_buffer, partial <> data)
        next_line(peer)
    end
  end

  defp next_request(peer), do: peer |> next_line() |> Jason.decode!()

  defp send_reply(peer, message), do: :ok = :socket.send(peer, [Jason.encode!(message), ?\n])

  defp reply(vectors, type, match \\ fn _reply -> true end) do
    Enum.find(vectors["replies"], &(&1["type"] == type and match.(&1))) ||
      flunk("no #{type} reply among the vectors")
  end

  defp frame_vector(vectors, key, stream),
    do:
      Enum.find(vectors[key], &(&1["stream"] == stream)) || flunk("no #{key} on stream #{stream}")

  defp encoded(frame), do: Base.decode16!(frame["encoded_hex"], case: :lower)

  # Connects as a spawn's relay would: the vectors' attach frame, whose
  # payload is this spawn's token, opens the connection.
  defp attach(vectors, attach_path, token) do
    attach_frame = frame_vector(vectors, "frames", 3)
    assert <<3, 64::32, _token::binary-size(64)>> = encoded(attach_frame)
    assert byte_size(token) == 64

    {:ok, conn} =
      :gen_tcp.connect({:local, attach_path}, 0, [:binary, active: false, packet: :raw])

    :ok = :gen_tcp.send(conn, <<3, 64::32>> <> token)
    conn
  end
end
