# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Locus.Backends.ServiceTest do
  @moduledoc """
  The backends service over a loopback port, met with the shared vectors
  (`tests/fixtures/locus_backends.json`) at their own instant and boot:
  every route and the lifetime every answer names; each control type's
  round trip through the vectors, a status's answer held in the answering
  count from before it is collected until it is written; every invalid
  body refused with its refusal; header-first refusals that close the connection with the body
  unread; the body bounds and the hash check; every fence vector
  (`fence_rejected`) replayed against a fresh service, a held message's
  body sent only once the messages after it are answered; the session
  route's round trips through the vectors, its refusals before and after
  the body, a message of one mode to a session of the other refused, and,
  through the test environment's `Locus.DirectLauncher`, a
  session end to end: lines sent and received, the owner's secrets masked
  in every line, a recv replayed by its `after`, and the bytes an answer
  carries held in the answering count until it is written; and the close route: no
  success before the release, whoever follows the session or owns its row
  by then, nothing of another version's, row's or athanor's ended, and a
  place kept held past the bound.

  Unless a test says otherwise the service's launcher is a stub that
  starts nothing: a session's process never speaks, but for the stderr a
  vector names, and its release is never reported, so a retiring owner
  stays retiring for the length of a test.
  """

  use ExUnit.Case, async: false

  import Prima.Test.Wait

  alias Locus.Backends.{Backend, LeaseSweeper, Owners, Service}
  alias Prima.LocusBackends, as: LB

  @vectors Path.expand("../../../../../tests/fixtures/locus_backends.json", __DIR__)
           |> File.read!()
           |> Jason.decode!()

  @key Base.decode16!(@vectors["key_hex"], case: :lower)
  @boot @vectors["sync"]["fields"]["boot"]
  @cyfr_boot @vectors["sync"]["fields"]["cyfr_boot"]
  @athanor @vectors["owner"]["athanor"]
  @server @vectors["owner"]["server"]
  @g @vectors["owner"]["generation"]
  @e @vectors["owner"]["epoch"]
  @instant @vectors["hello"]["ts"]
  @owners Module.concat(__MODULE__, Table)
  @moved "sha256:" <> String.duplicate("cd", 32)
  @missing "sha256:" <> String.duplicate("ef", 32)
  # The backends role's count, of this suite's own, for a test whose
  # sessions name it.
  @output Module.concat(__MODULE__, Output)

  defmodule Launcher do
    @moduledoc false
    # Starts nothing: a spawn answers a handle whose process never speaks
    # but for the stderr the test set, and a release is never reported. The
    # pool is the test's; a kept home is made, empty, and reset or retired
    # at once.
    import Kernel, except: [send: 2]

    def pool_stats(agent, "backends") do
      case Agent.get(agent, & &1.pool) do
        "unavailable" ->
          {:error, {:launcher_unavailable, :timeout}}

        # An open's preparation the test holds until it says go.
        {:held, test} ->
          Kernel.send(test, {:preparing, self()})
          receive do: (:go -> {:ok, %{size: 64, free: 64, quarantined: 0}})

        pool ->
          {:ok, %{size: pool["size"], free: pool["free"], quarantined: pool["quarantined"]}}
      end
    end

    def spawn(agent, spec) do
      ref = make_ref()
      Agent.update(agent, &%{&1 | spawned: [spec | &1.spawned]})

      case Agent.get(agent, & &1.stderr_bytes) do
        0 -> :ok
        bytes -> Kernel.send(self(), {__MODULE__, ref, {:stderr, :binary.copy("x", bytes)}})
      end

      {:ok, %{ref: ref, spawn_id: nil, uid: nil, pid: nil}}
    end

    def send(_handle, _data), do: :ok
    def taken(_handle), do: :ok
    def signal(_handle, _sig), do: :ok
    def resize(_handle, _rows, _cols), do: :ok
    def release(_agent, _handle, _grace_ms), do: :ok
    # A process it starts is never released: a fence finds it held, and
    # an adoption, at a table's start, finds none held yet.
    def fence(_agent, _tag), do: :pending
    def adopt(_agent, _ledger, _heir), do: {:ok, []}
    # A pool with room for one session where the test names what holds it
    # (`room`), refusing every later one for room with that; else room for
    # every one.
    def place(agent, _id, _whose, _owner) do
      Agent.get_and_update(agent, fn
        %{room: nil} = state ->
          {{:ok, nil}, state}

        %{room: _held, placed: 0} = state ->
          {{:ok, nil}, %{state | placed: 1}}

        %{room: held} = state ->
          {:ok, held} = Prima.LocusPool.read_held(held)
          {{:error, {:no_memory, held}}, state}
      end)
    end

    def drop(_agent, _id), do: :ok
    def home_ensure(_agent, _athanor, _id), do: {:ok, 40_001}
    def home_measure(_agent, _id), do: {:ok, 0}
    def home_reset(_agent, _id), do: :ok
    def home_retire(_agent, _id), do: :ok

    # The packs the keeper holds, and every packs call it was asked, last
    # first.
    def packs_hold(agent, athanor, lifetime, digest) do
      Agent.get_and_update(agent, fn state ->
        held? = MapSet.member?(state.packs, {athanor, digest})
        call = {:hold, athanor, lifetime, digest}
        {{:ok, if(held?, do: :held, else: :missing)}, %{state | calls: [call | state.calls]}}
      end)
    end

    # A first part while another lifetime's put of the athanor is under way
    # is refused packs_busy, as cyfr-locus refuses it.
    def packs_put(agent, athanor, lifetime, digest, seq, last, data) do
      Agent.get_and_update(agent, fn state ->
        state = %{
          state
          | calls: [{:put, athanor, lifetime, digest, seq, last, data} | state.calls]
        }

        under_way = Map.get(state, :under_way, %{})

        cond do
          seq == 0 and Map.get(under_way, athanor, lifetime) != lifetime ->
            {{:error, {:refused, "packs_busy"}}, state}

          last ->
            {{:ok, :held},
             %{
               state
               | packs: MapSet.put(state.packs, {athanor, digest})
             }
             |> Map.put(:under_way, Map.delete(under_way, athanor))}

          true ->
            {{:ok, :taken}, Map.put(state, :under_way, Map.put(under_way, athanor, lifetime))}
        end
      end)
    end

    # The homes the vectors' `homes` answer names, in another order: the
    # service answers them sorted.
    def home_list(_agent),
      do:
        {:ok,
         ["vlt_01a09fee-3d4e-7f50-9b6c-7d8e9f0a1b2c", "vlt_01a09fee-2c3d-7e4f-8a5b-6c7d8e9f0a1b"]}
  end

  setup context do
    :ets.delete_all_objects(Service.Nonces)
    given = Map.get(context, :given, %{})

    launcher =
      start_supervised!(
        {Agent,
         fn ->
           %{
             pool: given["pool"] || %{"size" => 64, "free" => 64, "quarantined" => 0},
             stderr_bytes: given["stderr_bytes"] || 0,
             room: given["room"],
             placed: 0,
             packs: MapSet.new(),
             calls: [],
             spawned: []
           }
         end},
        id: :launcher
      )

    start_supervised!({Locus.Output, name: @output, bounds: Locus.Output.bounds().backends})
    clock = start_supervised!({Agent, fn -> 1_000_000 end}, id: :clock)
    now = start_supervised!({Agent, fn -> @instant end}, id: :now)
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :backends)

    {launcher_opts, session_opts} =
      case context[:launcher] do
        :direct ->
          {[launcher: Locus.DirectLauncher, launcher_server: []], [release_timeout_ms: 5_000]}

        nil ->
          {[launcher: Launcher, launcher_server: launcher], []}
      end

    session_opts = Keyword.merge(session_opts, Map.get(context, :session_opts, []))

    # Named, with a ledger of its own, so a test can start it again as the
    # table that adopts what it held.
    owners_opts =
      [
        name: @owners,
        ledger: make_ref(),
        boot: @boot,
        supervisor: supervisor,
        clock: fn -> Agent.get(clock, & &1) end,
        stop_grace_ms: 100,
        session_opts: session_opts
      ] ++ launcher_opts

    start_supervised!({Owners, owners_opts})

    server =
      start_supervised!(
        Locus.Backends.listener(
          plug:
            {Service,
             owners: @owners, key: @key, output: @output, now: fn -> Agent.get(now, & &1) end},
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        )
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    {:ok,
     port: port,
     clock: clock,
     now: now,
     supervisor: supervisor,
     launcher: launcher,
     owners: @owners,
     owners_opts: owners_opts}
  end

  # ————— the client —————

  defp route(name), do: @vectors["routes"][name]

  defp connect(port) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw], 5_000)

    socket
  end

  defp head(path, length, headers, method \\ "POST") do
    [
      "#{method} #{path} HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-length: #{length}\r\n",
      Enum.map(headers, fn {name, value} -> [name, ": ", value, "\r\n"] end),
      "\r\n"
    ]
  end

  # Posts `body` and reads the whole answer: `%{status, headers, body, socket}`,
  # the socket still open for a test that asks whether the service closed it.
  defp post(port, path, body, headers \\ [], method \\ "POST") do
    socket = connect(port)
    :ok = :gen_tcp.send(socket, [head(path, byte_size(body), headers, method), body])
    socket |> response("") |> Map.put(:socket, socket)
  end

  defp response(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        [status_line | lines] = String.split(head, "\r\n")
        [_version, code | _reason] = String.split(status_line, " ")

        headers =
          Map.new(lines, fn line ->
            [name, value] = String.split(line, ":", parts: 2)
            {String.downcase(name), String.trim(value)}
          end)

        case String.to_integer(code) do
          100 ->
            response(socket, rest)

          status ->
            length = String.to_integer(headers["content-length"] || "0")
            %{status: status, headers: headers, body: exactly(socket, rest, length)}
        end

      [_partial] ->
        {:ok, more} = :gen_tcp.recv(socket, 0, 30_000)
        response(socket, buffer <> more)
    end
  end

  defp exactly(_socket, buffer, length) when byte_size(buffer) >= length,
    do: binary_part(buffer, 0, length)

  defp exactly(socket, buffer, length) do
    {:ok, more} = :gen_tcp.recv(socket, 0, 30_000)
    exactly(socket, buffer <> more, length)
  end

  # Whether the service closed the connection once it answered.
  defp closed?(%{socket: socket}) do
    closed = :gen_tcp.recv(socket, 0, 5_000) == {:error, :closed}
    :gen_tcp.close(socket)
    closed
  end

  defp at(%{now: now}, ts), do: Agent.update(now, fn _ -> ts end)

  defp seq, do: System.unique_integer([:positive, :monotonic]) + 1_000

  # A control message signed as CYFR signs one.
  defp control(ctx, message, opts \\ []) do
    body =
      Keyword.get_lazy(opts, :body, fn ->
        {:ok, body} = LB.encode_control(message)
        body
      end)

    ts = Keyword.get(opts, :ts, Agent.get(ctx.now, & &1))

    fields = %{
      generation: Keyword.get(opts, :generation, @g),
      seq: Keyword.get_lazy(opts, :seq, &seq/0),
      cyfr_boot: @cyfr_boot,
      boot: Keyword.get(opts, :boot, if(message[:type] == :hello, do: "-", else: @boot)),
      ts: ts
    }

    {:ok, header} = LB.control_header(LB.control_key(@key), fields, body)
    post(ctx.port, route("control"), body, [{"x-cyfr-auth", header}])
  end

  defp sync_message(programs, env, opts \\ []) do
    owner = %{athanor: @athanor, server: Keyword.get(opts, :server, @server)}
    e = Keyword.get(opts, :e, @e)

    {:ok, sealed} =
      LB.seal(
        LB.seal_key(@key),
        Map.merge(owner, %{generation: Keyword.get(opts, :generation, @g), epoch: e}),
        @boot,
        Jason.encode!(env)
      )

    %{
      type: :sync,
      owner: owner,
      e: e,
      lease_ms: 30_000,
      idle_ms: 600_000,
      programs: programs,
      sealed: sealed
    }
  end

  defp program(name, command),
    do: %{
      name: name,
      command: command,
      env_names: ["API_TOKEN"],
      home: :scratch,
      home_max_bytes: nil
    }

  @canary "sk-canary-0123456789"

  defp fetch_sync(ctx, command \\ "exec cat") do
    answer =
      control(
        ctx,
        sync_message([program("fetch", command)], %{"fetch" => %{"API_TOKEN" => @canary}})
      )

    assert answer.status == 200
  end

  # A session message, signed with the owner's key.
  defp invoke(ctx, message, opts \\ []) do
    body =
      cond do
        is_binary(message) ->
          message

        true ->
          {:ok, body} =
            message
            |> Map.merge(%{
              owner: %{athanor: @athanor, server: @server},
              e: Keyword.get(opts, :epoch, @e)
            })
            |> LB.encode_session()

          body
      end

    ts = Agent.get(ctx.now, & &1)
    epoch = Keyword.get(opts, :epoch, @e)
    owner = %{athanor: @athanor, server: @server, generation: @g, epoch: epoch}
    {:ok, owner_key} = LB.owner_key(@key, owner)
    boot = Keyword.get(opts, :boot, @boot)

    fields =
      Map.merge(owner, %{boot: boot, ts: ts, nonce: "n_#{System.unique_integer([:positive])}"})

    {:ok, header} = LB.invoke_header(owner_key, fields, Keyword.get(opts, :signed, body))
    post(ctx.port, route("session"), body, [{"x-cyfr-auth", header}])
  end

  # A close of the lifetime `opened` names, signed by the owner version that
  # says it opened it.
  defp close(ctx, opened, opts \\ []) do
    owner = %{
      athanor: Keyword.get(opts, :athanor, @athanor),
      server: Keyword.get(opts, :server, @server),
      generation: Keyword.get(opts, :generation, @g),
      epoch: Keyword.get(opts, :epoch, @e)
    }

    {:ok, body} =
      opened
      |> named()
      |> Map.merge(%{owner: Map.take(owner, [:athanor, :server]), e: owner.epoch})
      |> LB.encode_close()

    body = Keyword.get(opts, :body, body)
    {:ok, owner_key} = LB.owner_key(@key, owner)

    fields =
      Map.merge(owner, %{
        boot: Keyword.get(opts, :boot, @boot),
        ts: Keyword.get_lazy(opts, :ts, fn -> Agent.get(ctx.now, & &1) end),
        nonce: Keyword.get_lazy(opts, :nonce, fn -> "n_#{System.unique_integer([:positive])}" end)
      })

    {:ok, header} = LB.invoke_header(owner_key, fields, body)
    post(ctx.port, route("close"), body, [{"x-cyfr-auth", header}])
  end

  defp assert_closed(answer) do
    assert answer.status == 200, answer.body
    assert {:ok, %{status: :closed}} = LB.read_close_answer(answer.body)
  end

  # The one session's process, its launcher's release held until the test
  # lets it go.
  defp held_release(ctx) do
    [{_id, pid, _type, _modules}] = DynamicSupervisor.which_children(ctx.supervisor)
    %{handle: handle} = :sys.get_state(pid)
    on_exit(fn -> resume(handle) end)
    :sys.suspend(handle.server)
    {pid, handle}
  end

  defp resume(handle) do
    :sys.resume(handle.server)
  catch
    :exit, _gone -> :ok
  end

  # Until the service holds the close, which it does only unanswered.
  defp await_held(ctx) do
    wait_until(fn -> map_size(:sys.get_state(ctx.owners).held) == 1 end, 5_000)
  end

  # The open that was answered, which is what closes it, and its session.
  defp opened!(ctx, opts \\ []) do
    open = open_message(opts)
    answer = invoke(ctx, open, Keyword.take(opts, [:epoch]))
    assert answer.status == 200, answer.body
    assert {:ok, %{session: session}} = LB.read_session_answer(:open, answer.body)
    Map.put(open, :session, session)
  end

  defp named(opened), do: Map.take(opened, [:program, :home_id, :key, :mode, :lifetime])

  defp sync_at(ctx, e) do
    programs = [program("fetch", "exec cat")]
    answer = control(ctx, sync_message(programs, %{"fetch" => %{"API_TOKEN" => @canary}}, e: e))
    assert answer.status == 200, answer.body
  end

  defp open_message(opts \\ []) do
    %{
      type: :open,
      program: "fetch",
      home_id: nil,
      key: Keyword.get(opts, :key, "mcp"),
      mode: Keyword.get(opts, :mode, :run),
      lifetime:
        Keyword.get_lazy(opts, :lifetime, fn ->
          LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
        end),
      argv: Keyword.get(opts, :argv, [])
    }
    |> Map.merge(Map.new(Keyword.take(opts, [:rows, :cols])))
  end

  defp json(%{body: body}), do: Jason.decode!(body)

  # The owner version the session messages here are signed by, as the
  # owners' table admits it.
  defp owner_invoke, do: %{athanor: @athanor, server: @server, generation: @g, epoch: @e}

  defp refusal(code), do: Enum.find(@vectors["refusals"], &(&1["code"] == code))

  defp assert_refused(answer, code) do
    %{"status" => status, "body" => body} = refusal(code)
    assert {answer.status, answer.body} == {status, body}
    assert answer.headers["x-cyfr-boot"] == @boot
  end

  # ————— routes —————

  describe "the routes" do
    test "health answers the protocol version and the release, without a key", ctx do
      answer = post(ctx.port, route("health"), LB.health_body())
      assert answer.status == 200
      assert answer.headers["x-cyfr-boot"] == @boot
      assert json(answer) == %{"version" => 9, "release" => Prima.Version.current()}

      assert_refused(post(ctx.port, route("health"), ~s({"version":1})), "version")
      assert_refused(post(ctx.port, route("health"), ~s({"version":2})), "version")
      assert_refused(post(ctx.port, route("health"), ~s({})), "version")
      assert_refused(post(ctx.port, route("health"), ~s({"version":9,"x":1})), "bad_request")
      assert_refused(post(ctx.port, route("health"), "nope"), "bad_request")

      too_large = post(ctx.port, route("health"), String.duplicate(" ", 4097))
      assert_refused(too_large, "too_large")
      assert too_large.headers["connection"] == "close"
    end

    test "a path or method that is no operation is refused, naming the lifetime", ctx do
      assert_refused(post(ctx.port, "/locus/v1/backends/nope", ""), "bad_request")
      assert_refused(post(ctx.port, "/locus/v1/builds/build", ""), "bad_request")
      assert_refused(post(ctx.port, route("control"), "", [], "GET"), "bad_request")
      assert_refused(post(ctx.port, route("session"), "", [], "GET"), "bad_request")
      assert_refused(post(ctx.port, "/locus/v1/backends/mcp", "{}"), "bad_request")
    end
  end

  # ————— control —————

  describe "control" do
    test "each control type round-trips through the vectors", ctx do
      # A version of another server row at an earlier generation, for the
      # vectors' reconcile to retire.
      other = "mcp_01a09fee-1b2c-7d3e-8f40-5a6b7c8d9e0f"
      programs = [%{program("fetch", "exec cat") | env_names: []}]

      seeded =
        control(
          ctx,
          sync_message(programs, %{"fetch" => %{}}, server: other, generation: 2, e: 4),
          generation: 2,
          seq: 1,
          ts: @instant - 1
        )

      assert seeded.status == 200

      for type <- ~w(hello reconcile sync renew release status home homes) do
        v = @vectors[type]
        at(ctx, v["ts"])
        answer = post(ctx.port, route("control"), v["body"], [{"x-cyfr-auth", v["header"]}])
        assert answer.status == 200, "#{type}: #{answer.body}"
        assert answer.headers["x-cyfr-boot"] == @boot
        assert {:ok, read} = LB.read_answer(String.to_existing_atom(type), answer.body), type

        case type do
          # What a live service answers of these is the vectors' own bytes.
          t when t in ~w(hello reconcile sync release home homes) ->
            assert answer.body == v["answer"], type

          "renew" ->
            assert [%{athanor: @athanor, server: @server, e: @e, state: :running}] =
                     read.renewed

            assert read.unknown == []

          # The release before it retired the owner the status names.
          "status" ->
            assert read.owners == []
        end
      end
    end

    test "every invalid body is refused with the refusal the vectors name, on its route", ctx do
      fetch_sync(ctx)

      for vector <- @vectors["invalid_messages"] do
        answer =
          case Jason.decode(vector["body"]) do
            {:ok, %{"type" => type}} when type in ~w(open send recv input output resize close) ->
              invoke(ctx, vector["body"])

            _ ->
              control(ctx, %{}, body: vector["body"])
          end

        assert_refused(answer, vector["refusal"])
      end
    end

    test "the header is verified before the body is read, and a refusal closes the connection",
         ctx do
      v = @vectors["status"]
      at(ctx, v["ts"])
      # The status's own fields and body, signed under a key not this service's.
      fields =
        Map.new(v["fields"], fn {name, value} -> {String.to_existing_atom(name), value} end)

      {:ok, other_key_header} =
        LB.control_header(LB.control_key(:crypto.strong_rand_bytes(32)), fields, v["body"])

      [_, mac] = String.split(v["header"], " mac=")
      tampered = String.replace(v["header"], mac, String.reverse(mac))

      for headers <- [
            [],
            [{"x-cyfr-auth", other_key_header}],
            [{"x-cyfr-auth", tampered}],
            [{"x-cyfr-auth", @vectors["open"]["header"]}],
            [{"x-cyfr-auth", v["header"]}, {"x-cyfr-auth", v["header"]}]
          ] do
        answer = post(ctx.port, route("control"), v["body"], headers)
        assert_refused(answer, "unauthorized")
        assert answer.headers["connection"] == "close"
        assert closed?(answer)
      end

      # Outside the window of this clock.
      at(ctx, v["ts"] + LB.window_ms() + 1)
      answer = post(ctx.port, route("control"), v["body"], [{"x-cyfr-auth", v["header"]}])
      assert_refused(answer, "unauthorized")
    end

    test "a body past its bound is refused unread, one not the one signed is unauthorized", ctx do
      max = LB.max_control_bytes()
      body = ~s({"version":9,"type":"status","owners":[]})

      fields = %{generation: @g, seq: seq(), cyfr_boot: @cyfr_boot, boot: @boot, ts: @instant}
      {:ok, header} = LB.control_header(LB.control_key(@key), fields, body)

      # Declared past the bound: nothing of it is read.
      socket = connect(ctx.port)
      :ok = :gen_tcp.send(socket, head(route("control"), max + 1, [{"x-cyfr-auth", header}]))
      answer = socket |> response("") |> Map.put(:socket, socket)
      assert_refused(answer, "too_large")
      assert closed?(answer)

      # Another body than the one the header hashed.
      answer = post(ctx.port, route("control"), body <> " ", [{"x-cyfr-auth", header}])
      assert_refused(answer, "unauthorized")

      # The first message at a sequence is applied; its header again is stale.
      answer = post(ctx.port, route("control"), body, [{"x-cyfr-auth", header}])
      assert answer.status == 200

      assert_refused(
        post(ctx.port, route("control"), body, [{"x-cyfr-auth", header}]),
        "stale_control"
      )
    end

    # A status names no deadline: it asks the answering count, without
    # waiting, for the most its collection and its answer can hold, for
    # each owner it names sixteen programs, each a stderr tail of 65,536
    # bytes reported as at most three bytes a byte and encoded as at most
    # six, with a kilobyte for each program's other members, two for the
    # owner's and one for the answer's.
    test "a status asks the answering count for the most it can hold, before collecting, without waiting, and gives it back once written",
         ctx do
      named = [%{athanor: "ath_room", server: "srv_room"}]
      room = 1 * (16 * (7 * 65_536 + 1_024) + 2_048) + 1_024

      assert %{status: 200} = control(ctx, %{type: :status, owners: named})

      wait_until(fn ->
        Locus.Output.held(@output) |> Map.take([:answering, :answering_peak, :waiting]) == %{
          answering: 0,
          answering_peak: room,
          waiting: 0
        }
      end)

      # With no room now, it is refused at once, and nothing waits.
      bound = Locus.Output.bounds().backends.answering

      assert {:ok, full} =
               Locus.Output.reserve(@output, bound, System.monotonic_time(:millisecond) + 5_000)

      started = System.monotonic_time(:millisecond)
      assert_refused(control(ctx, %{type: :status, owners: named}), "unavailable")
      assert System.monotonic_time(:millisecond) - started < 1_000
      assert %{waiting: 0} = Locus.Output.held(@output)
      Locus.Output.return(full)
    end

    test "a hello names no lifetime, and answers this one", ctx do
      answer = control(ctx, %{type: :hello, g: @g, cyfr_boot: @cyfr_boot})
      assert answer.status == 200

      assert %{
               "boot" => @boot,
               "pool" => %{"size" => 64, "free" => 64}
             } = json(answer)

      refute Map.has_key?(json(answer), "memory")

      # A hello whose members are not its header's is no hello.
      assert_refused(
        control(ctx, %{type: :hello, g: @g + 1, cyfr_boot: @cyfr_boot}),
        "bad_request"
      )

      assert_refused(control(ctx, %{type: :hello, g: @g, cyfr_boot: "boot_other"}), "bad_request")
    end
  end

  # ————— the fences —————

  describe "the fence vectors" do
    for vector <- @vectors["fence_rejected"] do
      @tag given: Map.get(vector, "given", %{})
      @tag fence: vector
      test "#{vector["name"]} is refused #{vector["refusal"]}", ctx do
        fence(ctx, ctx.fence)
      end
    end

    test "cover every fence the service keeps" do
      covered = @vectors["fence_rejected"] |> Enum.map(& &1["refusal"]) |> Enum.uniq()

      for code <- ~w(stale_boot stale_control stale_epoch epoch_ahead conflict lapsed
                     unknown_owner replay capacity unavailable too_many_owners
                     status_too_large nonce_cache_full),
          do: assert(code in covered, code)
    end
  end

  defp fence(ctx, %{"name" => name, "sequence" => sequence, "refusal" => code} = vector) do
    given = Map.get(vector, "given", %{})

    if held = given["nonces_held"], do: hold_nonces(held)

    messages = Enum.filter(sequence, &Map.has_key?(&1, "route"))
    refused = Enum.find(messages, & &1["hold"]) || List.last(messages)

    {held, answers} =
      Enum.reduce(sequence, {nil, %{}}, fn
        %{"advance_ms" => ms}, acc ->
          Agent.update(ctx.clock, &(&1 + ms))
          acc

        %{"hold" => true} = message, {nil, answers} ->
          at(ctx, message["now"])
          {hold(ctx.port, message), answers}

        message, {held, answers} ->
          at(ctx, message["now"])
          if message == refused and given["stderr_bytes"], do: await_stderr(ctx, messages, given)
          {held, Map.put(answers, message, send_message(ctx.port, message))}
      end)

    answers = if held, do: Map.put(answers, refused, release(held)), else: answers

    for message <- messages, message != refused do
      assert answers[message].status == message["status"], "#{name}: #{answers[message].body}"
    end

    answer = answers[refused]

    # A session the pool found no room for carries what holds it.
    if given["room"] do
      assert {answer.status, answer.body} == {409, @vectors["capacity_held"]["body"]}, name
    else
      assert_refused(answer, code)
    end

    if refused["read_body"] == false,
      do: assert(answer.headers["connection"] == "close", name)
  end

  defp send_message(port, message),
    do: post(port, route(message["route"]), message["body"], headers(message))

  defp headers(message),
    do: [{"x-cyfr-auth", message["header"]} | Map.to_list(Map.get(message, "headers", %{}))]

  # The head sent with `expect: 100-continue`: the service's asking for the
  # body is the event that says the checks before the body passed.
  defp hold(port, message) do
    socket = connect(port)

    headers = [{"expect", "100-continue"} | headers(message)]

    :ok =
      :gen_tcp.send(socket, head(route(message["route"]), byte_size(message["body"]), headers))

    continued(socket, "")
    {socket, message}
  end

  defp continued(socket, buffer) do
    if String.contains?(buffer, "\r\n\r\n") do
      assert buffer =~ ~r/\AHTTP\/1\.1 100 Continue\r\n/
    else
      {:ok, more} = :gen_tcp.recv(socket, 0, 30_000)
      continued(socket, buffer <> more)
    end
  end

  defp release({socket, message}) do
    :ok = :gen_tcp.send(socket, message["body"])
    socket |> response("") |> Map.put(:socket, socket)
  end

  defp hold_nonces(count) do
    rows =
      for i <- 1..count,
          do: {{@athanor, @server, @g, @e, "held_#{i}"}, System.system_time(:millisecond) * 2}

    true = :ets.insert(Service.Nonces, rows)
  end

  # Every session the vector's opens started has its stderr: the status
  # the vector asks for is whole.
  defp await_stderr(ctx, messages, %{"stderr_bytes" => bytes}) do
    wanted = min(bytes, LB.stderr_tail_bytes())
    named = Enum.count(messages, &(&1["route"] == "session"))

    wait_until(
      fn ->
        children = DynamicSupervisor.which_children(ctx.supervisor)

        length(children) == named and
          Enum.all?(children, fn {_, pid, _, _} ->
            byte_size(Backend.status(pid, 5_000).stderr_tail) >= wanted
          end)
      end,
      5_000
    )
  end

  # ————— sessions —————

  # ————— packs —————

  @digest "sha256:" <> String.duplicate("ab", 32)

  defp packs_sync(ctx, opts \\ []) do
    program = Map.put(program("fetch", "exec cat"), :packs, Keyword.get(opts, :packs, true))
    env = %{"fetch" => %{"API_TOKEN" => @canary}}
    answer = control(ctx, sync_message([program], env, Keyword.take(opts, [:e])))
    assert answer.status == 200, answer.body
  end

  defp packs_message(type, lifetime, extra \\ %{}) do
    %{type: type, program: "fetch", home_id: nil, key: "mcp", mode: :run, lifetime: lifetime}
    |> Map.merge(%{digest: @digest})
    |> Map.merge(extra)
  end

  defp put_part(seq, last, part), do: %{seq: seq, last: last, part: part}

  defp packs_calls(ctx), do: ctx.launcher |> Agent.get(& &1.calls) |> Enum.reverse()

  describe "packs" do
    test "a hold and a put reach the keeper of the owner's person, a warm hold puts nothing, and the open names the generation",
         ctx do
      packs_sync(ctx)
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))

      answer = invoke(ctx, packs_message(:packs_hold, lifetime))
      assert answer.status == 200, answer.body
      assert {:ok, %{state: :missing}} = LB.read_session_answer(:packs_hold, answer.body)

      for {seq, last, part, state} <- [
            {0, false, "one", %{state: :taken}},
            {1, true, "two", %{state: :held, digest: @digest}}
          ] do
        answer = invoke(ctx, packs_message(:packs_put, lifetime, put_part(seq, last, part)))
        assert answer.status == 200, answer.body
        assert {:ok, state} == LB.read_session_answer(:packs_put, answer.body)
      end

      again = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      answer = invoke(ctx, packs_message(:packs_hold, again))

      assert {:ok, %{state: :held, digest: @digest}} ==
               LB.read_session_answer(:packs_hold, answer.body)

      assert packs_calls(ctx) == [
               {:hold, @athanor, lifetime, @digest},
               {:put, @athanor, lifetime, @digest, 0, false, "one"},
               {:put, @athanor, lifetime, @digest, 1, true, "two"},
               {:hold, @athanor, again, @digest}
             ]

      # The open names the generation, its person's, and the spawn binds it.
      answer = invoke(ctx, Map.put(open_message(lifetime: again), :packs, @digest))
      assert answer.status == 200, answer.body

      wait_until(fn -> Agent.get(ctx.launcher, & &1.spawned) != [] end, 5_000)
      [spec] = Agent.get(ctx.launcher, & &1.spawned)
      assert spec.packs == %{athanor: @athanor, digest: @digest}
    end

    test "a put's first part while another put of the person's is under way is refused packs_busy, apart from unavailable",
         ctx do
      packs_sync(ctx)
      one = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      two = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      assert invoke(ctx, packs_message(:packs_put, one, put_part(0, false, "one"))).status == 200

      assert_refused(
        invoke(ctx, packs_message(:packs_put, two, put_part(0, false, "one"))),
        "packs_busy"
      )

      assert invoke(ctx, packs_message(:packs_put, one, put_part(1, true, "two"))).status == 200
      assert invoke(ctx, packs_message(:packs_put, two, put_part(0, false, "one"))).status == 200
    end

    test "a put is refused before its first part, and again at its last, for another owner's row, a program that loads none or another boot",
         ctx do
      packs_sync(ctx)
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      first = packs_message(:packs_put, lifetime, put_part(0, false, "one"))

      # Another owner's row, named in the body under this owner's signature.
      {:ok, other} =
        first
        |> Map.merge(%{owner: %{athanor: @athanor, server: "mcp_other"}, e: @e})
        |> LB.encode_session()

      assert_refused(invoke(ctx, other), "bad_request")
      # Another boot's signature.
      assert_refused(invoke(ctx, first, boot: "bb_" <> String.duplicate("0", 32)), "stale_boot")
      # A lifetime of another boot.
      other_boot =
        LB.new_lifetime("bb_" <> String.duplicate("1", 32), :crypto.strong_rand_bytes(16))

      assert_refused(invoke(ctx, %{first | lifetime: other_boot}), "lifetime_over")
      assert packs_calls(ctx) == []

      # The first part lands; the owner then loads none at its next epoch,
      # and the last part, signed by the version that sent the first, is
      # refused and never reaches the keeper.
      assert invoke(ctx, first).status == 200
      packs_sync(ctx, packs: false, e: @e + 1)
      last = packs_message(:packs_put, lifetime, put_part(1, true, "two"))
      refused = invoke(ctx, last)
      assert refused.status in [409], refused.body
      assert {:ok, code} = LB.read_refusal(refused.body)
      assert code in [:stale_epoch, :unknown_owner, :lapsed]

      # At that epoch the program loads none: the last part is refused there too.
      assert_refused(invoke(ctx, last, epoch: @e + 1), "bad_request")
      assert packs_calls(ctx) == [{:put, @athanor, lifetime, @digest, 0, false, "one"}]
    end

    test "an open naming packs, a hold or a put, for a program that loads none, is refused and spends nothing",
         ctx do
      packs_sync(ctx, packs: false)
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))

      assert_refused(invoke(ctx, packs_message(:packs_hold, lifetime)), "bad_request")

      assert_refused(
        invoke(ctx, packs_message(:packs_put, lifetime, put_part(0, true, ""))),
        "bad_request"
      )

      assert_refused(
        invoke(ctx, Map.put(open_message(lifetime: lifetime), :packs, @digest)),
        "bad_request"
      )

      assert packs_calls(ctx) == []
      assert Agent.get(ctx.launcher, & &1.spawned) == []

      # The lifetime is still to open: nothing of it was fenced.
      assert invoke(ctx, open_message(lifetime: lifetime)).status == 200
    end

    test "a hold of a lifetime its close has fenced is refused", ctx do
      packs_sync(ctx)
      closed = open_message()
      assert_closed(close(ctx, closed))

      assert_refused(invoke(ctx, packs_message(:packs_hold, closed.lifetime)), "lifetime_over")
      assert packs_calls(ctx) == []
    end

    test "a hold of a lifetime whose session runs is held at the generation its open named, " <>
           "whatever it names, and reaches no keeper; the next lifetime's hold goes there",
         ctx do
      packs_sync(ctx)
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      open = Map.put(open_message(lifetime: lifetime), :packs, @digest)
      opened = invoke(ctx, open)

      assert {:ok, %{session: session, resumed: false}} =
               LB.read_session_answer(:open, opened.body)

      # The packs moved on since the open: the store names another digest.
      moved = "sha256:" <> String.duplicate("cd", 32)
      again = invoke(ctx, open)
      same = invoke(ctx, packs_message(:packs_hold, lifetime))
      other = invoke(ctx, packs_message(:packs_hold, lifetime, %{digest: moved}))

      put =
        invoke(
          ctx,
          packs_message(:packs_put, lifetime, %{digest: moved, seq: 0, last: true, part: "x"})
        )

      next = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      next_hold = invoke(ctx, packs_message(:packs_hold, next, %{digest: moved}))

      assert %{
               again: {again.status, LB.read_session_answer(:open, again.body)},
               same: {same.status, LB.read_session_answer(:packs_hold, same.body)},
               other: {other.status, LB.read_session_answer(:packs_hold, other.body)},
               put: {put.status, LB.read_refusal(put.body)},
               next: {next_hold.status, LB.read_session_answer(:packs_hold, next_hold.body)},
               calls: packs_calls(ctx)
             } == %{
               again: {200, {:ok, %{status: :running, session: session, resumed: true}}},
               same: {200, {:ok, %{state: :held, digest: @digest}}},
               other: {200, {:ok, %{state: :held, digest: @digest}}},
               put: {LB.status(:lifetime_over), {:ok, :lifetime_over}},
               next: {200, {:ok, %{state: :missing}}},
               calls: [{:hold, @athanor, next, moved}]
             }
    end

    test "a hold of a lifetime whose open is preparing is held at the generation that open named, " <>
           "whatever it names, and reaches no keeper",
         ctx do
      packs_sync(ctx)
      test = self()
      Agent.update(ctx.launcher, &%{&1 | pool: {:held, test}})
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      open = Map.put(open_message(lifetime: lifetime), :packs, @digest)
      opening = Task.async(fn -> invoke(ctx, open) end)
      assert_receive {:preparing, preparation}, 5_000
      Agent.update(ctx.launcher, &%{&1 | packs: MapSet.new([{@athanor, @moved}])})
      warm = invoke(ctx, packs_message(:packs_hold, lifetime, %{digest: @moved}))
      cold = invoke(ctx, packs_message(:packs_hold, lifetime, %{digest: @missing}))
      send(preparation, :go)
      Task.shutdown(opening, :brutal_kill)

      assert %{
               warm: {warm.status, LB.read_session_answer(:packs_hold, warm.body)},
               cold: {cold.status, LB.read_session_answer(:packs_hold, cold.body)},
               calls: packs_calls(ctx)
             } == %{
               warm: {200, {:ok, %{state: :held, digest: @digest}}},
               cold: {200, {:ok, %{state: :held, digest: @digest}}},
               calls: []
             }
    end

    # The session's spawn waits past the test, so it stays starting.
    @tag session_opts: [delay_ms: 60_000]
    test "a hold of a lifetime whose session is starting is held at the generation its open named",
         ctx do
      packs_sync(ctx)
      lifetime = LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
      open = Map.put(open_message(lifetime: lifetime), :packs, @digest)
      opening = Task.async(fn -> invoke(ctx, open) end)

      wait_until(
        fn ->
          ctx.owners
          |> :sys.get_state()
          |> Map.fetch!(:owners)
          |> Map.values()
          |> Enum.any?(&(&1.sessions != %{}))
        end,
        5_000
      )

      held =
        invoke(
          ctx,
          packs_message(:packs_hold, lifetime, %{digest: "sha256:" <> String.duplicate("cd", 32)})
        )

      assert %{
               held: {held.status, LB.read_session_answer(:packs_hold, held.body)},
               spawned: Agent.get(ctx.launcher, & &1.spawned),
               calls: packs_calls(ctx)
             } == %{held: {200, {:ok, %{state: :held, digest: @digest}}}, spawned: [], calls: []}

      Task.shutdown(opening, :brutal_kill)
    end
  end

  describe "the session route" do
    test "each session message reads and verifies as the vectors say", ctx do
      fetch_sync(ctx)

      # The vectors' open, at its instant: a session of its own, answered
      # in the open answer's shape.
      v = @vectors["open"]
      at(ctx, v["fields"]["ts"])
      answer = post(ctx.port, route("session"), v["body"], [{"x-cyfr-auth", v["header"]}])
      assert answer.status == 200, answer.body

      assert {:ok, %{status: :running, resumed: false}} =
               LB.read_session_answer(:open, answer.body)

      # The vectors' other messages name a session this service never
      # opened: read and verified, they are refused as unknown.
      for type <- ~w(send recv input output resize) do
        v = @vectors[type]
        at(ctx, v["fields"]["ts"])
        answer = post(ctx.port, route("session"), v["body"], [{"x-cyfr-auth", v["header"]}])
        assert_refused(answer, "unknown_session")
      end

      # A close of one is answered closed: nothing is held for it.
      v = @vectors["close"]
      at(ctx, v["fields"]["ts"])
      answer = post(ctx.port, route("close"), v["body"], [{"x-cyfr-auth", v["header"]}])
      assert answer.status == 200, answer.body
      assert answer.body == v["answer"]
    end

    test "the vectors' terminal open reads and verifies, in its program's scratch home", ctx do
      answer =
        control(
          ctx,
          sync_message([program("fetch", "exec cat")], %{
            "fetch" => %{"API_TOKEN" => @canary}
          })
        )

      assert answer.status == 200

      v = @vectors["open_terminal"]
      at(ctx, v["fields"]["ts"])
      answer = post(ctx.port, route("session"), v["body"], [{"x-cyfr-auth", v["header"]}])
      assert answer.status == 200, answer.body
      assert {:ok, %{session: id} = opened} = LB.read_session_answer(:open, answer.body)
      assert opened == %{status: :running, session: id, resumed: false}
    end

    @tag session_opts: [release_timeout_ms: 25]
    test "a message of one mode to a session of the other is refused, and a run names no size",
         ctx do
      fetch_sync(ctx)

      run_open = open_message()
      run = invoke(ctx, run_open)
      assert {:ok, %{session: run}} = LB.read_session_answer(:open, run.body)

      # A terminal on a scratch program, under the same key: a session of
      # its own.
      terminal_open = open_message(mode: :terminal, rows: 24, cols: 80)
      terminal = invoke(ctx, terminal_open)
      assert terminal.status == 200, terminal.body
      assert {:ok, %{session: terminal} = opened} = LB.read_session_answer(:open, terminal.body)
      assert opened == %{status: :running, session: terminal, resumed: false}
      assert terminal != run

      bytes = %{type: :input, bytes: "y\r"}
      output = %{type: :output, after: 0, max_wait_ms: 0}
      resize = %{type: :resize, rows: 50, cols: 132}
      send = %{type: :send, lines: ["x"]}
      recv = %{type: :recv, after: 0, max_wait_ms: 0}

      for message <- [bytes, output, resize],
          do: assert_refused(invoke(ctx, Map.put(message, :session, run)), "bad_request")

      for message <- [send, recv],
          do: assert_refused(invoke(ctx, Map.put(message, :session, terminal)), "bad_request")

      # Each mode's own messages reach its session.
      for {message, type, expected} <- [
            {Map.put(send, :session, run), :send, %{status: :running}},
            {Map.put(recv, :session, run), :recv, %{lines: [], dropped: 0, running: true}},
            {Map.put(bytes, :session, terminal), :input, %{status: :running}},
            {Map.put(resize, :session, terminal), :resize, %{status: :running}},
            {Map.put(output, :session, terminal), :output,
             %{chunks: [], dropped: 0, running: true}}
          ] do
        answer = invoke(ctx, message)
        assert answer.status == 200, answer.body
        assert {:ok, read} = LB.read_session_answer(type, answer.body)
        assert Map.reject(read, fn {_k, v} -> v == nil end) == expected, inspect(type)
      end

      # A close takes either mode's session. This launcher reports no
      # release, so each ends and neither's place is said to be back.
      for {open, session, message, type} <- [
            {run_open, run, recv, :recv},
            {terminal_open, terminal, output, :output}
          ] do
        assert_refused(close(ctx, open), "unavailable")
        answer = invoke(ctx, Map.put(message, :session, session))
        assert {:ok, %{running: false}} = LB.read_session_answer(type, answer.body)
      end

      # A run open naming a size is refused as it is read.
      {:ok, body} =
        open_message()
        |> Map.merge(%{owner: %{athanor: @athanor, server: @server}, e: @e})
        |> LB.encode_session()

      sized = body |> Jason.decode!() |> Map.merge(%{"rows" => 24, "cols" => 80})
      assert_refused(invoke(ctx, Jason.encode!(sized)), "bad_request")
    end

    test "memory's cause, then the session's vacancy, then its end: every later answer names the cause",
         ctx do
      for {cause, spelled} <- [cap: "cap", machine: "machine", either: "either"] do
        fetch_sync(ctx)
        # A key of its own for each cause: each is a process of its own.
        opened = invoke(ctx, open_message(key: spelled))
        assert {:ok, %{session: session}} = LB.read_session_answer(:open, opened.body)
        {:ok, pid, :run, nil} = Owners.session(ctx.owners, owner_invoke(), session)
        %{handle: %{ref: ref}} = :sys.get_state(pid)

        # The launcher says the leader was killed for memory, then that
        # nothing of it is left: the cause reaches the owners before the
        # vacancy.
        Kernel.send(pid, {Launcher, ref, {:exited, nil, "SIGKILL", cause}})
        Kernel.send(pid, {Launcher, ref, :released})

        wait_until(
          fn ->
            match?({:ok, _, _, ^cause}, Owners.session(ctx.owners, owner_invoke(), session))
          end,
          5_000
        )

        recv = fn ->
          answer = invoke(ctx, %{type: :recv, session: session, after: 0, max_wait_ms: 0})
          assert answer.status == 200, answer.body
          assert Jason.decode!(answer.body)["ended_by"] == spelled
          LB.read_session_answer(:recv, answer.body)
        end

        assert {:ok, %{running: false, ended_by: ^cause}} = recv.()

        sent = invoke(ctx, %{type: :send, session: session, lines: ["late"]})

        assert {:ok, %{status: :ended, ended_by: ^cause}} =
                 LB.read_session_answer(:send, sent.body)

        # With no process left to answer, the owners' kept cause answers.
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000

        wait_until(
          fn -> match?({:ok, nil, _, _}, Owners.session(ctx.owners, owner_invoke(), session)) end,
          5_000
        )

        assert {:ok, %{running: false, ended_by: ^cause}} = recv.()

        sent = invoke(ctx, %{type: :send, session: session, lines: ["later"]})

        assert {:ok, %{status: :ended, ended_by: ^cause}} =
                 LB.read_session_answer(:send, sent.body)
      end
    end

    test "a session whose process goes while a recv waits on it answers the cause its owners kept",
         ctx do
      fetch_sync(ctx)
      opened = invoke(ctx, open_message(key: "gone"))
      assert {:ok, %{session: session}} = LB.read_session_answer(:open, opened.body)
      {:ok, pid, :run, nil} = Owners.session(ctx.owners, owner_invoke(), session)
      %{handle: %{ref: ref}} = :sys.get_state(pid)

      # The recv is answered by the session itself, which it waits in.
      waiting =
        Task.async(fn ->
          invoke(ctx, %{type: :recv, session: session, after: 0, max_wait_ms: 10_000})
        end)

      wait_until(fn -> match?(%{waiters: [_]}, :sys.get_state(pid)) end, 5_000)

      # Memory ends the leader; its owners keep the cause; the session's
      # process then goes before it answers the recv.
      Kernel.send(pid, {Launcher, ref, {:exited, nil, "SIGKILL", :machine}})

      wait_until(
        fn ->
          match?({:ok, _, _, :machine}, Owners.session(ctx.owners, owner_invoke(), session))
        end,
        5_000
      )

      monitor = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 5_000

      answer = Task.await(waiting, 15_000)
      assert answer.status == 200, answer.body

      assert {:ok, %{running: false, ended_by: :machine}} =
               LB.read_session_answer(:recv, answer.body)
    end

    test "a session ended for no memory says no cause", ctx do
      fetch_sync(ctx)
      opened = invoke(ctx, open_message())
      assert {:ok, %{session: session}} = LB.read_session_answer(:open, opened.body)
      {:ok, pid, :run, nil} = Owners.session(ctx.owners, owner_invoke(), session)
      %{handle: %{ref: ref}} = :sys.get_state(pid)
      Kernel.send(pid, {Launcher, ref, {:exited, 1, nil, nil}})
      Kernel.send(pid, {Launcher, ref, :released})

      answer =
        invoke(ctx, %{type: :recv, session: session, after: 0, max_wait_ms: 2_000})

      assert {:ok, %{running: false, ended_by: nil}} = LB.read_session_answer(:recv, answer.body)
      refute answer.body =~ "ended_by"
    end

    @tag launcher: :direct
    test "a session end to end: lines sent and received, masked, replayed, closed", ctx do
      fetch_sync(ctx, ~s(echo "token $API_TOKEN"; exec cat))

      open = open_message()
      opened = invoke(ctx, open)
      assert opened.status == 200, opened.body

      assert {:ok, %{session: session, resumed: false}} =
               LB.read_session_answer(:open, opened.body)

      again = invoke(ctx, open)

      assert {:ok, %{session: ^session, resumed: true}} =
               LB.read_session_answer(:open, again.body)

      sent = invoke(ctx, %{type: :send, session: session, lines: ["hello", "again"]})
      assert {:ok, %{status: :running}} = LB.read_session_answer(:send, sent.body)

      recv = fn after_seq ->
        answer =
          invoke(ctx, %{type: :recv, session: session, after: after_seq, max_wait_ms: 2_000})

        assert answer.status == 200, answer.body
        {:ok, read} = LB.read_session_answer(:recv, answer.body)
        read
      end

      wait_until(fn -> length(recv.(0).lines) == 3 end, 10_000)
      read = recv.(0)
      assert Enum.map(read.lines, & &1.text) == ["token [REDACTED]", "hello", "again"]
      refute inspect(read) =~ @canary
      assert %{running: true, dropped: 0} = read

      # Replayed by the same after, the same lines; past them, none.
      assert Enum.map(recv.(1).lines, & &1.text) == ["hello", "again"]
      assert Enum.map(recv.(1).lines, & &1.text) == ["hello", "again"]

      past =
        invoke(ctx, %{type: :recv, session: session, after: 3, max_wait_ms: 0})

      assert {:ok, %{lines: []}} = LB.read_session_answer(:recv, past.body)

      assert_closed(close(ctx, open))
      assert :sys.get_state(ctx.owners).reservations == %{}
      assert %{running: false} = recv.(3)

      sent = invoke(ctx, %{type: :send, session: session, lines: ["late"]})
      assert {:ok, %{status: :ended}} = LB.read_session_answer(:send, sent.body)
    end

    @tag launcher: :direct
    @tag session_opts: [output: @output]
    test "a recv's answer holds its bytes in the answering count until it is written, then gives them back",
         ctx do
      fetch_sync(ctx)
      opened = invoke(ctx, open_message())
      assert {:ok, %{session: session}} = LB.read_session_answer(:open, opened.body)
      sent = invoke(ctx, %{type: :send, session: session, lines: ["hello"]})
      assert {:ok, %{status: :running}} = LB.read_session_answer(:send, sent.body)

      wait_until(
        fn -> Locus.Output.held(@output).unread > 0 end,
        5_000,
        "the line to be buffered"
      )

      answer = invoke(ctx, %{type: :recv, session: session, after: 0, max_wait_ms: 0})
      assert {:ok, %{lines: [%{text: "hello"}]}} = LB.read_session_answer(:recv, answer.body)
      assert Locus.Output.held(@output).answering_peak == byte_size(~s("hello")) + 32

      # The connection stays open, and with it the process that wrote the
      # answer: only its return gives the bytes back.
      wait_until(
        fn -> Locus.Output.held(@output).answering == 0 end,
        5_000,
        "the written answer's grant to be returned"
      )

      :gen_tcp.close(answer.socket)
    end

    @tag launcher: :direct
    test "a close answers only once the release has given the place back, and an open then starts",
         ctx do
      fetch_sync(ctx)
      session = opened!(ctx, key: "first")
      {_pid, handle} = held_release(ctx)
      closing = Task.async(fn -> close(ctx, session) end)

      await_held(ctx)
      assert Task.yield(closing, 0) == nil, "closed was answered before the release"

      resume(handle)
      assert_closed(Task.await(closing, 10_000))
      opened!(ctx, key: "second")
    end

    for gone <- [:dead_session, :released_owner, :replaced_owner, :lapsed_owner, :adopted_ending] do
      @tag launcher: :direct
      @tag gone: gone
      test "a close of a #{gone} waits for the release, then an open starts", ctx do
        fetch_sync(ctx)
        session = opened!(ctx)
        {pid, handle} = held_release(ctx)

        case ctx.gone do
          :dead_session ->
            Process.exit(pid, :kill)

          :released_owner ->
            released = %{type: :release, owners: [%{athanor: @athanor, server: @server, e: @e}]}
            assert control(ctx, released).status == 200

          :replaced_owner ->
            sync_at(ctx, @e + 1)

          :lapsed_owner ->
            Agent.update(ctx.clock, &(&1 + 30_000))
            assert :ok = LeaseSweeper.sweep(ctx.owners)

          :adopted_ending ->
            # As the service's tree restarts: the table, and every session
            # process after it.
            stop_supervised!(Owners)
            Process.exit(pid, :kill)
            start_supervised!({Owners, ctx.owners_opts})
        end

        closing = Task.async(fn -> close(ctx, session) end)
        await_held(ctx)
        assert Task.yield(closing, 0) == nil, "closed was answered before the release"

        resume(handle)
        assert_closed(Task.await(closing, 10_000))

        sync_at(ctx, @e + 1)
        opened!(ctx, key: "after", epoch: @e + 1)
      end
    end

    @tag launcher: :direct
    test "a close names a lifetime of the last boot and drains the process this boot adopted",
         ctx do
      fetch_sync(ctx)
      session = opened!(ctx)
      {pid, handle} = held_release(ctx)

      stop_supervised!(Owners)
      Process.exit(pid, :kill)
      next = "bb_" <> String.duplicate("1", 32)
      start_supervised!({Owners, Keyword.put(ctx.owners_opts, :boot, next)})

      closing = Task.async(fn -> close(ctx, session, boot: next) end)
      await_held(ctx)
      assert Task.yield(closing, 0) == nil, "closed was answered before the adopted release"

      resume(handle)
      assert_closed(Task.await(closing, 10_000))
    end

    @tag launcher: :direct
    test "a lapse alone, with no close asked, gives the place back, and only at the release",
         ctx do
      fetch_sync(ctx)
      opened!(ctx)
      {_pid, handle} = held_release(ctx)
      held = fn -> map_size(:sys.get_state(ctx.owners).reservations) end

      Agent.update(ctx.clock, &(&1 + 30_000))
      assert :ok = LeaseSweeper.sweep(ctx.owners)
      assert held.() == 1

      resume(handle)
      wait_until(fn -> held.() == 0 end, 5_000)
    end

    @tag launcher: :direct
    @tag session_opts: [release_timeout_ms: 25]
    test "past the bound a close is unavailable and the place stays held, until a retry finds it back",
         ctx do
      fetch_sync(ctx)
      session = opened!(ctx, key: "first")
      {_pid, handle} = held_release(ctx)

      assert_refused(close(ctx, session), "unavailable")
      assert map_size(:sys.get_state(ctx.owners).reservations) == 1

      resume(handle)
      assert_closed(close(ctx, session))
      opened!(ctx, key: "second")
    end

    @tag launcher: :direct
    test "a close ends nothing of another version, row or athanor", ctx do
      fetch_sync(ctx)
      sync_at(ctx, @e + 1)
      successor = opened!(ctx, epoch: @e + 1)

      for {named, proof} <- [
            {successor, []},
            {successor, [epoch: @e + 2]},
            {successor, [epoch: @e + 1, generation: @g - 1]},
            {successor, [epoch: @e + 1, server: "mcp_other"]},
            {successor, [epoch: @e + 1, athanor: "ath_other"]},
            # Its own version, naming another lifetime or another key.
            {%{
               successor
               | lifetime: LB.new_lifetime(@boot, :crypto.strong_rand_bytes(16))
             }, [epoch: @e + 1]},
            {%{successor | key: "another"}, [epoch: @e + 1]},
            {%{successor | mode: :terminal}, [epoch: @e + 1]}
          ] do
        assert_closed(close(ctx, named, proof))
        recv = %{type: :recv, session: successor.session, after: 0, max_wait_ms: 0}
        answer = invoke(ctx, recv, epoch: @e + 1)

        assert {:ok, %{running: true}} = LB.read_session_answer(:recv, answer.body),
               inspect({named, proof})
      end
    end

    @tag launcher: :direct
    test "a close's proof is refused replayed, at an old boot, and for another body", ctx do
      fetch_sync(ctx)
      session = opened!(ctx)

      old = close(ctx, session, boot: "bb_" <> String.duplicate("0", 32))
      assert_refused(old, "stale_boot")
      assert old.headers["connection"] == "close"

      {:ok, other} =
        session
        |> named()
        |> Map.merge(%{owner: %{athanor: @athanor, server: "mcp_other"}, e: @e})
        |> LB.encode_close()

      assert_refused(close(ctx, session, body: other), "bad_request")

      nonce = "n_close_once"
      assert_closed(close(ctx, session, nonce: nonce))
      assert_refused(close(ctx, session, nonce: nonce), "replay")
    end

    @tag launcher: :direct
    test "an open a worker signs after its close was answered is refused, and starts nothing",
         ctx do
      fetch_sync(ctx)
      use = open_message(key: "worker")
      assert_closed(close(ctx, use))

      # Signed now: a header of its own, later than the close's.
      at(ctx, @instant + 1_000)
      late = invoke(ctx, use)

      assert {late.status, json(late)["error"]} == {409, "lifetime_over"},
             "an open signed after its close was admitted"

      assert :sys.get_state(ctx.owners).reservations == %{}
    end

    @tag launcher: :direct
    test "a fence holds for the boot, whatever the wall clock does", ctx do
      fetch_sync(ctx)
      use = open_message(key: "rollback")
      assert_closed(close(ctx, use))

      # The wall runs on past any window and is then set back.
      at(ctx, @instant + 3_600_000)
      assert :ok = Owners.sweep(ctx.owners)
      at(ctx, @instant)
      late = invoke(ctx, use)

      assert {late.status, json(late)["error"]} == {409, "lifetime_over"},
             "a rolled back clock reopened a closed lifetime"
    end

    @tag launcher: :direct
    test "a second holder of a key in one epoch waits for the first's release, and the first's delayed close ends nothing of it",
         ctx do
      fetch_sync(ctx)
      first = open_message(key: "thread")
      opened = invoke(ctx, first)
      assert {:ok, %{session: session}} = LB.read_session_answer(:open, opened.body)

      second = open_message(key: "thread")
      opening = Task.async(fn -> invoke(ctx, second) end)

      assert Task.yield(opening, 300) == nil,
             "the second holder was handed the first's process"

      assert_closed(close(ctx, first))
      answer = Task.await(opening, 10_000)
      assert {:ok, %{session: next, resumed: false}} = LB.read_session_answer(:open, answer.body)
      assert next != session

      # The first's close again, delayed and signed after the second opened.
      at(ctx, @instant + 1_000)
      assert_closed(close(ctx, first))
      recv = invoke(ctx, %{type: :recv, session: next, after: 0, max_wait_ms: 0})
      assert {:ok, %{running: true}} = LB.read_session_answer(:recv, recv.body)
    end

    @tag launcher: :direct
    test "a lost answer's retry, however late, answers what still runs, and admits nothing once it ended",
         ctx do
      fetch_sync(ctx, "read -r line; exit 0")
      use = open_message(key: "retried")

      # The answer the caller never read.
      lost = invoke(ctx, use)
      assert {:ok, %{session: session}} = LB.read_session_answer(:open, lost.body)

      # Much later, signed again, so inside the header's window.
      at(ctx, @instant + 90_000)
      retry = invoke(ctx, use)

      assert {:ok, %{session: ^session, resumed: true}} =
               LB.read_session_answer(:open, retry.body)

      assert map_size(:sys.get_state(ctx.owners).reservations) == 1

      assert invoke(ctx, %{type: :send, session: session, lines: ["x"]}).status == 200
      wait_until(fn -> :sys.get_state(ctx.owners).reservations == %{} end, 10_000)

      retry = invoke(ctx, use)

      assert {retry.status, json(retry)["error"]} == {409, "lifetime_over"},
             "a late retry of an ended lifetime started a process"

      assert :sys.get_state(ctx.owners).reservations == %{}
    end

    @tag launcher: :direct
    test "a lifetime never closed is admitted however late, and one of another boot never",
         ctx do
      fetch_sync(ctx)
      minted = open_message(key: "late")
      other = LB.new_lifetime("bb_" <> String.duplicate("0", 32), :crypto.strong_rand_bytes(16))

      at(ctx, @instant + 3_600_000)
      assert invoke(ctx, minted).status == 200
      assert_refused(invoke(ctx, open_message(key: "other", lifetime: other)), "lifetime_over")
    end

    @tag launcher: :direct
    test "a nonce is kept through the last millisecond its signature is accepted", ctx do
      fetch_sync(ctx)
      named = open_message(key: "endpoint")
      once = [nonce: "n_endpoint", ts: @instant]
      assert_closed(close(ctx, named, once))

      last = @instant + LB.window_ms()
      at(ctx, last)
      assert_refused(close(ctx, named, once), "replay")

      :ok = Service.forget_expired_nonces(last)
      assert_refused(close(ctx, named, once), "replay")

      at(ctx, last + 1)
      assert close(ctx, named, once).status == 401
    end

    test "a session message is refused before its body for its owner, and after it for its shape",
         ctx do
      fetch_sync(ctx)

      # No owner at that epoch: refused with the body unread.
      answer = invoke(ctx, open_message(), epoch: @e + 1)
      assert_refused(answer, "epoch_ahead")
      assert answer.headers["connection"] == "close"

      # A body other than the one signed.
      {:ok, body} =
        open_message()
        |> Map.merge(%{owner: %{athanor: @athanor, server: @server}, e: @e})
        |> LB.encode_session()

      assert_refused(invoke(ctx, body <> " ", signed: body), "unauthorized")

      # A body naming another owner than its signature.
      {:ok, other} =
        open_message()
        |> Map.merge(%{owner: %{athanor: @athanor, server: "mcp_other"}, e: @e})
        |> LB.encode_session()

      assert_refused(invoke(ctx, other), "bad_request")

      # A control body on the session route, and a program the owner lacks.
      assert_refused(invoke(ctx, @vectors["status"]["body"]), "bad_request")
      assert_refused(invoke(ctx, %{open_message() | program: "nope"}), "unknown_program")

      unknown = "ss_" <> String.duplicate("9", 32)
      recv = %{type: :recv, session: unknown, after: 0, max_wait_ms: 0}
      assert_refused(invoke(ctx, recv), "unknown_session")
    end

    test "a session body past its bound is refused unread", ctx do
      fetch_sync(ctx)
      max = LB.max_session_bytes()
      owner = %{athanor: @athanor, server: @server, generation: @g, epoch: @e}
      {:ok, owner_key} = LB.owner_key(@key, owner)
      fields = Map.merge(owner, %{boot: @boot, ts: @instant, nonce: "n_big"})
      {:ok, header} = LB.invoke_header(owner_key, fields, "{}")

      socket = connect(ctx.port)
      :ok = :gen_tcp.send(socket, head(route("session"), max + 1, [{"x-cyfr-auth", header}]))
      answer = socket |> response("") |> Map.put(:socket, socket)
      assert_refused(answer, "too_large")
      assert closed?(answer)
    end
  end
end
