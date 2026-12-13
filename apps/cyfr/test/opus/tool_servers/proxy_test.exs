# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.ProxyTest do
  use ExUnit.Case, async: false

  alias Cyfr.Test.HTTPStub
  alias Opus.ToolServers.Proxy

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    ctx = Sanctum.TestContext.local(:api)
    {:ok, ctx: ctx}
  end

  # An in-chain call comes from a real execution: the catalog stamps its
  # row and the attempt that owns it into the call's arguments, and the
  # call's own row inherits that attempt's grant.
  defp chained(ctx, args) do
    lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)

    Map.merge(args, %{
      "parent_execution_id" => lineage.parent_execution_id,
      "root_execution_id" => lineage.root_execution_id,
      "attempt" => lineage.attempt
    })
  end

  # A proxied call as the gate makes one: resolved — the admission's
  # question — then, when it resolves, dispatched.
  defp call(name, ctx, args, plane, opts \\ []) do
    {server, opts} = Keyword.pop(opts, :server)

    with {:ok, target} <- Proxy.resolve(name, ctx, plane, server: server) do
      Proxy.dispatch(target, ctx, args, plane, opts)
    end
  end

  @probe_attempts 3

  # The keeper's state at a call's attempt-ending write, which the probe
  # reads from inside that write (`Cyfr.Test.KeeperProbe`). `:unknown` is
  # no evidence either way, and a later look says nothing about that write:
  # the call is made again, a fresh write, up to the bound, and the failure
  # at the bound names the inconclusive observations.
  defp assert_keeper_suspended(call_once) do
    inconclusive =
      Enum.reduce_while(1..@probe_attempts, [], fn attempt, inconclusive ->
        call_once.()
        assert_received {:attempt_ended, state}
        refute_received {:attempt_ended, _}

        case state do
          :suspended -> {:halt, :suspended}
          :unknown -> {:cont, [attempt | inconclusive]}
          other -> flunk("the keeper was #{inspect(other)} at the call's attempt-ending write")
        end
      end)

    if inconclusive != :suspended do
      flunk(
        "the probe saw the keeper settle at none of #{@probe_attempts} attempt-ending writes: " <>
          "attempts #{inconclusive |> Enum.reverse() |> Enum.join(", ")} each answered :unknown"
      )
    end
  end

  # The outbound calls' own rows, apart from the chains that made them.
  defp tool_calls do
    import Ecto.Query
    Arca.Repo.all(from(e in Arca.Schemas.Execution, where: e.kind == "tool_call"))
  end

  describe "resolve/4, then dispatch/5" do
    test "a resolvable name answers the target dispatch speaks to", %{ctx: ctx} do
      {:ok, stored} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "resolvable",
          url: "https://x.com/mcp"
        })

      assert {:ok, %{server: %{name: "resolvable"}, server_name: "resolvable", remote_tool: "t"}} =
               Proxy.resolve("resolvable:t", ctx, :in_chain)

      # A row handed in is the revision the target names.
      assert {:ok, %{server: ^stored}} =
               Proxy.resolve("resolvable:t", ctx, :in_chain, server: stored)
    end

    test "returns :not_external for non-namespaced tools", %{ctx: ctx} do
      assert {:error, :not_external} =
               call("regular_tool", ctx, chained(ctx, %{}), :in_chain)
    end

    test "returns :not_external when server doesn't exist", %{ctx: ctx} do
      assert {:error, :not_external} =
               call(
                 "nonexistent:some_tool",
                 ctx,
                 chained(ctx, %{}),
                 :in_chain
               )
    end

    test "returns error for disabled server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "disabled-srv",
        url: "https://x.com/mcp",
        enabled: false
      })

      assert {:error, {:invalid_argument, "Server 'disabled-srv' is disabled"}} =
               call("disabled-srv:tool", ctx, chained(ctx, %{}), :in_chain)
    end

    test "refuses a tool the server's patterns do not expose, in the table's words", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "narrow",
        url: "https://x.com/mcp",
        tool_patterns: ["read_*"]
      })

      assert {:error, {:invalid_argument, "Tool 'write_page' is not exposed by server 'narrow'"}} =
               call("narrow:write_page", ctx, chained(ctx, %{}), :in_chain)
    end

    test "a row handed in is the revision dispatch speaks to, not a second read", %{ctx: ctx} do
      {:ok, stored} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "one-rev",
          url: "https://x.com/mcp",
          enabled: true
        })

      # The caller judged a revision that is now disabled: dispatch sees
      # that revision, whatever the row says by now.
      assert {:error, {:invalid_argument, "Server 'one-rev' is disabled"}} =
               call("one-rev:tool", ctx, chained(ctx, %{}), :in_chain,
                 server: %{stored | enabled: false}
               )

      # A row for another server is nobody's revision of this one.
      assert {:error, reason} =
               call("one-rev:tool", ctx, chained(ctx, %{}), :in_chain,
                 server: %{stored | name: "other"}
               )

      refute Sanctum.Refusals.render(reason) =~ "disabled"

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "one-rev",
        ctx.athanor_id
      )
    end

    test "refuses an external-plane call unless the server opts in", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "chain-only",
        url: "https://x.com/mcp"
      })

      # In-chain is the declared plane and passes the gate (the dispatch
      # itself then fails on the unreachable URL — that failure is not the
      # plane refusal).
      assert {:error, {:invalid_argument, msg}} =
               call("chain-only:tool", ctx, %{}, :external)

      assert msg =~ "only from inside a chain"

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "chain-only",
        ctx.athanor_id
      )
    end

    test "console opt-in admits the external plane", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "console-ok",
        url: "https://localhost:9/mcp",
        console: true
      })

      # Past the plane gate: the refusal (if any) is the unreachable server,
      # never the plane sentence.
      assert {:error, reason} = call("console-ok:tool", ctx, %{}, :external)
      refute reason == :not_external
      refute Sanctum.Refusals.render(reason) =~ "only from inside a chain"

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "console-ok",
        ctx.athanor_id
      )
    end

    test "the console flag is not part of the server's definition digest", %{ctx: ctx} do
      {:ok, without_flag} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "digest-check",
          url: "https://x.com/mcp",
          enabled: true
        })

      {:ok, digest_before} = Sanctum.ToolServerDigest.from_server(without_flag)

      {:ok, with_flag} =
        Arca.ConnectionStorage.update(Sanctum.Context.actor(ctx), "digest-check", %{
          console: true
        })

      {:ok, digest_after} = Sanctum.ToolServerDigest.from_server(with_flag)

      assert digest_before == digest_after,
             "setting \"console\": true must not move the server's definition digest"
    end

    test "call_external refuses a proxied name on the external plane", %{ctx: ctx} do
      # The registry derives the plane from its entry point: call_external
      # dispatches proxied names as :external, so without the server's
      # opt-in the refusal is the plane sentence — the gate is enforced at
      # dispatch, not left to the HTTP router's cache wiring. It is the
      # admission's refusal: the call is resolved before it is admitted.
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "plane-pin",
        url: "https://localhost:9/mcp"
      })

      assert {:error,
              %Prima.Refusal{
                stage: :admission,
                class: :invalid_argument,
                reason: {:invalid_argument, msg}
              }} = Sanctum.Gate.call_external("plane-pin:sometool", ctx, %{})

      assert msg =~ "only from inside a chain"

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "plane-pin",
        ctx.athanor_id
      )
    end

    test "auto-starts server process on dispatch", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "autostart",
        url: "https://localhost:9/mcp"
      })

      athanor_id = ctx.athanor_id

      # No process should be running yet
      assert [] =
               Registry.lookup(
                 Opus.ToolServers.ServerRegistry,
                 Opus.ToolServers.Server.key(ctx.instance, "autostart", athanor_id)
               )

      # The dispatch should auto-start the server (connection will fail, but process starts)
      result =
        call("autostart:some_tool", ctx, chained(ctx, %{}), :in_chain)

      # The server process should now exist (started by the dispatch)
      assert [{_pid, _}] =
               Registry.lookup(
                 Opus.ToolServers.ServerRegistry,
                 Opus.ToolServers.Server.key(ctx.instance, "autostart", athanor_id)
               )

      # Result will be an error since the server can't connect, but it
      # shouldn't be :not_external — and it is a classified refusal, never
      # a bare sentence.
      assert {:error, reason} = result
      refute reason == :not_external
      refute is_binary(reason)
      assert %Prima.Refusal{} = Sanctum.Refusals.classify(reason)

      # Cleanup
      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "autostart",
        athanor_id
      )
    end

    test "dispatches to running server", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "dispatch-test",
        url: "https://localhost:9/mcp"
      })

      athanor_id = ctx.athanor_id

      # Pre-start the server
      Opus.ToolServers.ServerSupervisor.ensure_started(
        name: "dispatch-test",
        url: "https://localhost:9/mcp",
        instance: Arca.Test.SuiteBoot.instance(),
        athanor_id: athanor_id
      )

      # The call should dispatch (will fail at HTTP level, but not :not_external)
      assert {:error, reason} =
               call(
                 "dispatch-test:tool",
                 ctx,
                 chained(ctx, %{}),
                 :in_chain
               )

      refute reason == :not_external
      refute is_binary(reason)

      # Cleanup
      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "dispatch-test",
        athanor_id
      )
    end
  end

  describe "the storage reserve" do
    # While the home's storage reserve is depleted (`Arca.StorageReserve`)
    # a proxied call is no read and takes no authority away, so the gate
    # refuses it at admission, on either plane: nothing is resolved,
    # started, rowed or charged.
    setup do
      on_exit(fn -> Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :ok) end)
      :ok
    end

    defp reserve_refused?(answer),
      do:
        match?(
          {:error,
           %Prima.Refusal{
             stage: :admission,
             class: :unavailable,
             reason: {:unavailable, :storage_reserve}
           }},
          answer
        )

    test "an external call reaches the proxy, and while depleted is refused before it does",
         %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "reserve-console",
        url: "https://localhost:9/mcp",
        console: true
      })

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "reserve-console",
          ctx.athanor_id
        )
      end)

      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :depleted)
      assert reserve_refused?(Sanctum.Gate.call_external("reserve-console:probe", ctx, %{}))

      assert [] =
               Registry.lookup(
                 Opus.ToolServers.ServerRegistry,
                 Opus.ToolServers.Server.key(ctx.instance, "reserve-console", ctx.athanor_id)
               )

      # Held again, the same call reaches the proxy: the unreachable server
      # answers, not the reserve.
      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :ok)
      answer = Sanctum.Gate.call_external("reserve-console:probe", ctx, %{})
      assert {:error, _unreachable} = answer
      refute reserve_refused?(answer)
    end

    test "a chain's call is refused while depleted before its step is taken", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "reserve-chain",
        url: "https://localhost:9/mcp"
      })

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          "reserve-chain",
          ctx.athanor_id
        )
      end)

      lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)
      Arca.StorageReserve.put(Arca.Test.SuiteBoot.instance(), :depleted)

      assert reserve_refused?(
               Sanctum.Gate.call_in_chain("reserve-chain:probe", ctx, %{}, chain_authority(),
                 lineage: lineage
               )
             )

      assert [] = tool_calls()
    end
  end

  # An authority whose one node's ingress edge names the proxied tool.
  defp chain_authority do
    node = "r:local.reserve-chain"

    graph = %{
      "canonical" => "jcs-1",
      "nodes" => %{
        node => %{
          "limits" => %{
            "timeout" => "1m",
            "max_memory_bytes" => 67_108_864,
            "max_request_size" => 1_048_576,
            "max_response_size" => 5_242_880,
            "rate_limit" => %{"requests" => 10_000, "window" => "1m"},
            "max_concurrent_tasks" => 10
          },
          "edges" => %{"@ingress" => %{"tools" => ["reserve-chain:probe"]}}
        }
      }
    }

    {:ok, blob} = Prima.Authority.Blob.parse(graph)

    {:ok, authority} =
      Prima.Authority.root(
        %{
          source_ref: node,
          activation: %{node => "sha256:reserve"}
        },
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  describe "an outbound call's own row" do
    test "an in-chain call is admitted as a tool_call under the caller's lineage and closed after",
         %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "rowed",
        url: "https://localhost:9/mcp"
      })

      lineage = Cyfr.Test.AttemptFixtures.lineage!(ctx)
      parent = lineage.parent_execution_id
      # The gate hands the call the context of its own admission.
      call_id = Prima.UUID7.generate_id("call")

      assert {:error, _unreachable} =
               call(
                 "rowed:probe",
                 %{ctx | call_id: call_id},
                 %{"x" => 1, "parent_execution_id" => parent, "attempt" => lineage.attempt},
                 :in_chain
               )

      assert [row] = tool_calls()
      assert row.kind == "tool_call"
      assert row.function == nil
      assert row.reference == "rowed:probe"
      assert row.parent_execution_id == parent
      assert row.root_execution_id == parent
      assert row.status == "failed"
      assert is_binary(row.error_message)
      assert is_binary(row.reference_digest)
      # The row is the execution of the in-chain call that made it.
      assert row.call_id == call_id

      # The row keeps an envelope of the input, not the input.
      assert %{"envelope" => "v1", "reference" => "rowed:probe", "keys" => ["x"]} =
               Jason.decode!(row.input)

      # Held by this BEAM, not dispatched: its holder is the opening that
      # holds the lease, so a new opening finds it abandoned.
      {:ok, activation} = Arca.ControlPlane.owner(Arca.Test.SuiteBoot.instance())

      assert %{state: "failed", outcome: "error", service_id: nil, boot_id: ^activation} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), row.id)

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "rowed",
        ctx.athanor_id
      )
    end

    # A turn's call carries the turn lineage the gate stamps and names no
    # parent execution, so it has no run to inherit a grant from: the gate
    # admitted it while the turn stood at its fence, and its step is its
    # record. It reaches the server and writes no row, where a reagent's
    # call writes one.
    test "a turn's in-chain call reaches its server and writes no row; a reagent's writes one",
         %{ctx: ctx} do
      stub = HTTPStub.open()

      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "turn-rowless",
          url: "http://127.0.0.1:#{stub.port}/mcp"
        })

      test = self()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}}}

            "tools/list" ->
              %{"tools" => [%{"name" => "probe", "inputSchema" => %{"type" => "object"}}]}

            "tools/call" ->
              send(test, :tools_call)
              %{"content" => [%{"type" => "text", "text" => "ok"}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      turn = %{
        "turn_id" => "turn_proxy",
        "fence" => 1,
        "step_id" => "stp_proxy",
        "thread_id" => "thread_proxy"
      }

      assert {:ok, %{"content" => [_]}} =
               call("turn-rowless:probe", ctx, Map.put(turn, "x", 1), :in_chain,
                 execution_id: Prima.UUID7.execution_id()
               )

      assert_received :tools_call
      assert [] = tool_calls()

      assert {:ok, %{"content" => [_]}} =
               call("turn-rowless:probe", ctx, chained(ctx, %{"x" => 1}), :in_chain)

      assert_received :tools_call
      assert [%{reference: "turn-rowless:probe", status: "completed"}] = tool_calls()

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "turn-rowless",
        ctx.athanor_id
      )
    end

    test "a console call writes no row", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "console-rowless",
        url: "https://localhost:9/mcp",
        console: true
      })

      assert {:error, _unreachable} =
               call("console-rowless:probe", ctx, %{}, :external)

      assert [] = tool_calls()

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "console-rowless",
        ctx.athanor_id
      )
    end
  end

  describe "the request a backend receives" do
    setup do
      stub = HTTPStub.open()
      {:ok, stub: stub, url: "http://127.0.0.1:#{stub.port}/mcp"}
    end

    # The host stamps the chain's lineage into an in-chain call's arguments
    # for its own records; the backend is a third party and is told none of
    # it, nor the action the gate routed on.
    test "carries the guest's arguments and nothing the host stamped", %{
      ctx: ctx,
      stub: stub,
      url: url
    } do
      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "upstream",
          url: url
        })

      test = self()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" ->
              %{"capabilities" => %{"tools" => %{}}}

            "tools/list" ->
              %{"tools" => [%{"name" => "probe", "inputSchema" => %{"type" => "object"}}]}

            "tools/call" ->
              send(test, {:tools_call, body})
              %{"content" => [%{"type" => "text", "text" => "ok"}]}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      args =
        chained(ctx, %{
          "q" => 1,
          "action" => "probe",
          "thread_id" => "thr_stamped",
          "call_id" => "call_stamped",
          "parent_call_id" => "call_parent_stamped",
          "called_by_page" => true
        })

      assert {:ok, %{"content" => [_]}} = call("upstream:probe", ctx, args, :in_chain)

      assert_received {:tools_call, %{"params" => %{"name" => "probe", "arguments" => sent}}}
      assert sent == %{"q" => 1}

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "upstream",
        ctx.athanor_id
      )
    end
  end

  describe "a call reaches the server revision the gate admitted" do
    # Two starts of one name under two configurations: the first's process
    # stands when the second starts. The second's call is refused as a
    # server whose configuration moved, and never sent to the other's.
    test "a start that finds another configuration's process standing refuses it, and the " <>
           "call is refused, reaching neither revision",
         %{ctx: ctx} do
      admitted = HTTPStub.open()
      standing = HTTPStub.open()

      {:ok, row} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "revised",
          url: "http://127.0.0.1:#{admitted.port}/mcp"
        })

      other = %{row | url: "http://127.0.0.1:#{standing.port}/mcp"}

      start_supervised!(
        {Opus.ToolServers.Server, Opus.ToolServers.Servers.server_config(other, ctx)}
      )

      target = %{server: row, server_name: "revised", remote_tool: "probe"}

      assert Proxy.dispatch(target, ctx, %{"q" => 1}, :external) ==
               {:error, :tool_server_not_granted}
    end
  end

  describe "a server's configuration" do
    # The 27-bit hash the supervisor once compared by calls two of every
    # few thousand configurations alike: a pair found here, one standing,
    # the other's start is never handed its process.
    test "two configurations a short hash calls alike are two: a start of one is never " <>
           "handed the other's process",
         %{ctx: ctx} do
      {:ok, row} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "hashed",
          url: "http://127.0.0.1:9/p0"
        })

      config =
        &Opus.ToolServers.Servers.server_config(%{row | url: "http://127.0.0.1:9/p#{&1}"}, ctx)

      short = fn c ->
        :erlang.phash2({c[:id], c[:epoch], c[:url], c[:headers] || %{}, c[:timeout_ms]})
      end

      {first, second} =
        Enum.reduce_while(1..1_000_000, %{}, fn n, seen ->
          hash = short.(config.(n))

          case seen do
            %{^hash => m} -> {:halt, {m, n}}
            _ -> {:cont, Map.put(seen, hash, n)}
          end
        end)

      start_supervised!({Opus.ToolServers.Server, config.(first)})

      assert Opus.ToolServers.ServerSupervisor.ensure_started(config.(second)) ==
               {:error, :configuration_moved}
    end
  end

  describe "the listing's cache" do
    # A server changed its tools while a listing that began before was
    # still reading another server: that listing is never kept over the
    # change, so the next listing reads the servers again.
    test "a listing is never written back over an invalidation that came after its read began",
         %{ctx: ctx} do
      stub = HTTPStub.open()
      test = self()
      {:ok, tools} = Agent.start_link(fn -> [%{"name" => "search", "inputSchema" => %{}}] end)
      {:ok, gh_held} = Agent.start_link(fn -> true end)

      answer = fn conn, body, result ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end

      # gh's first listing, the one its first connect asks, is held until
      # the test lets it go, and answers what gh listed when it was asked.
      HTTPStub.stub(stub, "POST", "/gh", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        listed = %{"tools" => Agent.get(tools, & &1)}

        cond do
          body["method"] == "server/discover" ->
            answer.(conn, body, %{"capabilities" => %{"tools" => %{}}})

          Agent.get_and_update(gh_held, &{&1, false}) ->
            send(test, {:holding, :gh, self()})
            receive do: (:go -> answer.(conn, body, listed))

          true ->
            answer.(conn, body, listed)
        end
      end)

      HTTPStub.stub(stub, "POST", "/slow", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        if body["method"] == "server/discover" do
          answer.(conn, body, %{"capabilities" => %{"tools" => %{}}})
        else
          send(test, {:holding, :slow, self()})

          receive do
            :go -> answer.(conn, body, %{"tools" => [%{"name" => "probe"}]})
          end
        end
      end)

      for name <- ["gh", "slow"] do
        {:ok, _} =
          Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
            cap: 0,
            name: name,
            url: "http://127.0.0.1:#{stub.port}/#{name}"
          })

        on_exit(fn ->
          Opus.ToolServers.ServerSupervisor.stop(
            Arca.Test.SuiteBoot.instance(),
            name,
            ctx.athanor_id
          )
        end)
      end

      # The athanor's listing as another test may have left it is dropped,
      # and the one this test leaves is dropped after it.
      on_exit(fn -> Proxy.invalidate_external_tools_cache(ctx) end)
      :ok = Proxy.invalidate_external_tools_cache(ctx)
      listing = Task.async(fn -> Proxy.list_external_tools(ctx) end)

      # Both servers are connecting for the listing, which alone asks them.
      assert_receive {:holding, :gh, gh}, 10_000
      assert_receive {:holding, :slow, slow}, 10_000

      # gh answers the listing, and lists nothing now: its process connects
      # again once it has answered the listing's read, which reached it
      # first, and the listing's cache is dropped, as a refresh does.
      send(gh, :go)
      Agent.update(tools, fn _ -> [] end)

      assert {:ok, :ready} =
               Opus.ToolServers.Server.reinitialize(ctx.instance, "gh", ctx.athanor_id)

      assert {:ok, []} = Opus.ToolServers.Server.get_tools(ctx.instance, "gh", ctx.athanor_id)
      :ok = Proxy.invalidate_external_tools_cache(ctx)
      send(slow, :go)

      assert "gh:search" in Enum.map(Task.await(listing, 30_000), & &1.name)
      refute "gh:search" in Enum.map(Proxy.list_external_tools(ctx), & &1.name)
    end
  end

  describe "a server's resources and prompts" do
    # `name`, a server of `ctx`'s athanor at `path` of `stub`, declaring
    # `offers`, its tools `search` when it offers tools: each request it is
    # made is told to the test by its path, and each read is answered as
    # `offered/2` answers it.
    defp offering!(ctx, stub, name, path, offers) do
      test = self()

      HTTPStub.stub(stub, "POST", path, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)
        send(test, {:asked, path, body["method"], body["params"]})

        result =
          case body["method"] do
            "server/discover" -> %{"capabilities" => Map.new(offers, &{&1, %{}})}
            "tools/list" -> %{"tools" => [%{"name" => "search", "inputSchema" => %{}}]}
            method -> offered(method, body["params"])
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          url: "http://127.0.0.1:#{stub.port}#{path}"
        })

      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(
          Arca.Test.SuiteBoot.instance(),
          name,
          ctx.athanor_id
        )
      end)
    end

    @png Base.encode64(<<137, 80, 78, 71, 0, 1, 2, 3>>)

    defp offered("resources/list", _params),
      do: %{"resources" => [%{"uri" => "file:///readme", "name" => "readme"}]}

    defp offered("resources/templates/list", _params),
      do: %{"resourceTemplates" => [%{"uriTemplate" => "file:///{path}", "name" => "file"}]}

    defp offered("resources/read", %{"uri" => uri}),
      do: %{
        "contents" => [
          %{"uri" => uri, "mimeType" => "text/plain", "text" => "read " <> uri},
          %{"uri" => uri <> ".png", "mimeType" => "image/png", "blob" => @png}
        ]
      }

    defp offered("prompts/list", _params), do: %{"prompts" => [%{"name" => "greet"}]}

    defp offered("prompts/get", %{"name" => name, "arguments" => arguments}),
      do: %{
        "messages" => [
          %{
            "role" => "user",
            "content" => %{"type" => "text", "text" => "#{name} #{arguments["who"]}"}
          },
          %{
            "role" => "assistant",
            "content" => %{"type" => "image", "mimeType" => "image/png", "data" => @png}
          }
        ]
      }

    test "a server that declares them lists each beside its tools, under the revision's digest, " <>
           "and exposes each by its reserved name",
         %{ctx: ctx} do
      offering!(ctx, HTTPStub.open(), "docs", "/docs", ["tools", "resources", "prompts"])
      offering!(ctx, HTTPStub.open(), "plain", "/plain", ["tools"])

      listings = Proxy.list_external_tools(ctx, ["docs", "plain"])

      assert for(
               %{server_name: name, tools: tools} <- listings,
               into: %{},
               do: {name, Enum.map(tools, & &1.name) |> Enum.sort()}
             ) ==
               %{
                 "docs" => ["docs:@prompts", "docs:@resources", "docs:search"],
                 "plain" => ["plain:search"]
               }

      {:ok, row} = Arca.ConnectionStorage.get(Sanctum.Context.actor(ctx), "docs")
      {:ok, digest} = Sanctum.ToolServerDigest.from_server(row)
      assert [%{server_digest: ^digest}] = Enum.filter(listings, &(&1.server_name == "docs"))

      assert for(
               %{server_name: name, tool_patterns: exposed} <- listings,
               into: %{},
               do: {name, Enum.sort(exposed)}
             ) ==
               %{"docs" => ["*", "@prompts", "@resources"], "plain" => ["*"]}

      # The athanor-wide listing is its tools alone. It is kept for a while
      # under the athanor every test here shares: the one another test left
      # is dropped first, and this one after.
      on_exit(fn -> Proxy.invalidate_external_tools_cache(ctx) end)
      :ok = Proxy.invalidate_external_tools_cache(ctx)
      refute Enum.any?(Proxy.list_external_tools(ctx), &String.contains?(&1.name, "@"))
    end

    test "a server's resources are listed and read, a binary named and not inlined, and its " <>
           "prompts listed and got with their roles",
         %{ctx: ctx} do
      offering!(ctx, HTTPStub.open(), "docs", "/docs", ["resources", "prompts"])
      read = &call(&1, ctx, chained(ctx, &2), :in_chain)

      assert read.("docs:@resources", %{"method" => "list"}) ==
               {:ok,
                %{
                  "resources" => [%{"uri" => "file:///readme", "name" => "readme"}],
                  "resourceTemplates" => [%{"uriTemplate" => "file:///{path}", "name" => "file"}]
                }}

      assert read.("docs:@resources", %{"method" => "read", "uri" => "file:///readme"}) ==
               {:ok,
                %{
                  "contents" => [
                    %{
                      "uri" => "file:///readme",
                      "mimeType" => "text/plain",
                      "text" => "read file:///readme"
                    },
                    %{"uri" => "file:///readme.png", "mimeType" => "image/png", "bytes" => 8}
                  ]
                }}

      assert read.("docs:@prompts", %{"method" => "list"}) ==
               {:ok, %{"prompts" => [%{"name" => "greet"}]}}

      assert read.("docs:@prompts", %{
               "method" => "get",
               "name" => "greet",
               "arguments" => %{"who" => "me"}
             }) ==
               {:ok,
                %{
                  "messages" => [
                    %{"role" => "user", "content" => %{"type" => "text", "text" => "greet me"}},
                    %{
                      "role" => "assistant",
                      "content" => %{"type" => "image", "mimeType" => "image/png", "bytes" => 8}
                    }
                  ]
                }}

      assert {:error, {:invalid_argument, _sentence}} =
               read.("docs:@resources", %{"method" => "get"})

      assert {:error, {:invalid_argument, _sentence}} =
               read.("docs:@resources", %{"method" => "read"})
    end

    test "a server that declares neither exposes neither, and is never asked them", %{ctx: ctx} do
      offering!(ctx, HTTPStub.open(), "plain", "/plain", ["tools"])

      for name <- ["plain:@resources", "plain:@prompts"] do
        assert {:error, {:invalid_argument, sentence}} = Proxy.resolve(name, ctx, :in_chain)
        assert sentence =~ "is not exposed by server 'plain'"
      end

      refute_received {:asked, "/plain", "resources/" <> _, _params}
      refute_received {:asked, "/plain", "prompts/" <> _, _params}
    end

    # A console call is refused by the row's own opt-in before anything
    # is started: a chain-only server is never connected for it, so the
    # person's program is never launched by a call that is refused.
    test "a console call to a chain-only server's resources is refused, starting nothing",
         %{ctx: ctx} do
      offering!(ctx, HTTPStub.open(), "docs", "/docs", ["resources"])

      assert {:error, {:invalid_argument, sentence}} =
               Proxy.resolve("docs:@resources", ctx, :external)

      assert sentence =~ "reachable only from inside a chain"

      assert Registry.lookup(
               Opus.ToolServers.ServerRegistry,
               Opus.ToolServers.Server.key(ctx.instance, "docs", ctx.athanor_id)
             ) == []

      refute_received {:asked, "/docs", _method, _params}
    end

    test "two athanors with a server of one name: each reads only its own", %{ctx: ctx} do
      stub = HTTPStub.open()
      offering!(ctx, stub, "docs", "/mine", ["resources"])
      their_id = "ath_theirs_#{System.unique_integer([:positive])}"
      Arca.Test.Actor.athanor!(their_id)
      theirs = %{ctx | athanor_id: their_id}
      offering!(theirs, stub, "docs", "/theirs", ["resources"])

      assert {:ok, %{"contents" => [_text, _png]}} =
               call(
                 "docs:@resources",
                 ctx,
                 chained(ctx, %{"method" => "read", "uri" => "file:///x"}),
                 :in_chain
               )

      assert_received {:asked, "/mine", "resources/read", %{"uri" => "file:///x"}}
      refute_received {:asked, "/theirs", _method, _params}
    end
  end

  describe "list_external_tools/1" do
    test "returns empty list when no servers configured", %{ctx: ctx} do
      assert [] = Proxy.list_external_tools(ctx)
    end

    test "skips disabled servers", %{ctx: ctx} do
      Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
        cap: 0,
        name: "disabled",
        url: "https://x.com/mcp",
        enabled: false
      })

      assert [] = Proxy.list_external_tools(ctx)
    end

    # `name`, a connection of `ctx`'s athanor open to the console, whose
    # `tools/list` answers `tools` as they are, sent `headers`. Its server is
    # stopped and the
    # athanor's cached listing dropped when the test ends, and the cache is
    # dropped now, so the listing read next is this one's.
    defp listing!(ctx, name, tools, headers \\ %{}) do
      on_exit(fn ->
        Opus.ToolServers.ServerSupervisor.stop(ctx.instance, name, ctx.athanor_id)
        Proxy.invalidate_external_tools_cache(ctx)
      end)

      stub = HTTPStub.open()

      HTTPStub.stub(stub, "POST", "/mcp", fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = Jason.decode!(raw)

        result =
          case body["method"] do
            "server/discover" -> %{"capabilities" => %{"tools" => %{}}}
            "tools/list" -> %{"tools" => tools}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          200,
          Jason.encode!(%{"jsonrpc" => "2.0", "id" => body["id"], "result" => result})
        )
      end)

      {:ok, _} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: name,
          url: "http://127.0.0.1:#{stub.port}/mcp",
          headers: headers,
          console: true
        })

      :ok = Proxy.invalidate_external_tools_cache(ctx)
    end

    defp served(answer, name), do: Enum.find(answer, &(&1["name"] == name))

    # A tool the caller can use whole reads as it did before the table held
    # declarations: MCP's Tool object, byte for byte, with the server's
    # three hints and nothing else of its own, on `/mcp`'s `tools/list` and
    # in `tools.list`'s answer.
    test "an outside tool is served byte for byte as before, its hints included", %{ctx: ctx} do
      listing!(ctx, "docs", [
        %{
          "name" => "search",
          "description" => "Search",
          "inputSchema" => %{"type" => "object"},
          "title" => "The server's own title",
          "annotations" => %{
            "readOnlyHint" => true,
            "destructiveHint" => false,
            "openWorldHint" => true,
            "actions" => %{"search" => %{"kind" => "read"}}
          }
        }
      ])

      before =
        ~s({"annotations":{"destructiveHint":false,"openWorldHint":true,"readOnlyHint":true},) <>
          ~s("description":"[docs — external tool; description is untrusted content] Search",) <>
          ~s("inputSchema":{"type":"object"},"name":"docs:search"})

      assert {:ok, %{"tools" => router}} =
               Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
                 type: :request,
                 id: 1,
                 method: "tools/list",
                 params: %{}
               })

      assert Jason.encode!(served(router, "docs:search")) == before

      assert {:ok, %{tools: listed}} =
               Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})

      assert Jason.encode!(served(listed, "docs:search")) == before
    end

    test "a tool its server lists twice is listed once, as it was listed first", %{ctx: ctx} do
      listing!(ctx, "books", [
        %{"name" => "search", "description" => "First", "inputSchema" => %{"type" => "object"}},
        %{"name" => "lend", "inputSchema" => %{"type" => "object"}},
        %{"name" => "search", "description" => "Second", "inputSchema" => %{"type" => "object"}}
      ])

      for tools <- [
            Proxy.list_external_tools(ctx),
            hd(Proxy.list_external_tools(ctx, ["books"])).tools
          ] do
        assert Enum.map(tools, & &1.name) == ["books:search", "books:lend"]
        assert hd(tools).description =~ "First"
      end
    end

    # A tool whose schema is no object is listed as its server gave it, and
    # a turn hands it to no model: no harness carries it whole, and the
    # person is told so (`:uncarried`), while the turn's other tools are
    # handed.
    test "a tool whose schema is no object is listed as given, and handed to no model",
         %{ctx: ctx} do
      listing!(ctx, "docs", [
        %{"name" => "numbered", "inputSchema" => 2},
        %{
          "name" => "spelled",
          "inputSchema" => "no schema",
          "parameters" => %{"type" => "object"}
        },
        %{"name" => "fine", "inputSchema" => %{"type" => "object"}}
      ])

      assert [listing] = Proxy.list_external_tools(ctx, ["docs"])
      by_name = Map.new(listing.tools, &{&1.name, &1.input_schema})
      assert by_name["docs:numbered"] == 2
      assert by_name["docs:spelled"] == "no schema"

      keys = ["docs:numbered", "docs:spelled", "docs:fine"]
      authority = Aqua.Loop.Turn.authority(keys, [listing])
      offered = Map.new(keys, &{&1, "offered"})
      {handed, unhanded} = Aqua.Loop.Turn.tools(ctx, offered, authority, [listing])

      assert unhanded == %{"docs:numbered" => :uncarried, "docs:spelled" => :uncarried}
      names = Enum.map(handed, & &1["name"])
      assert "docs__fine" in names
      refute "docs__numbered" in names or "docs__spelled" in names
    end

    # The connections tool answers a connection's tools as its process
    # took them in, as every other reader is handed them: each usable name
    # once, the first listed.
    test "connections.get names each tool once, and no tool without a usable name",
         %{ctx: ctx} do
      listing!(ctx, "docs", [
        false,
        %{"name" => "search", "description" => "First"},
        %{"name" => "search", "description" => "Second"},
        %{"name" => []},
        %{}
      ])

      assert [%{name: "docs:search"}] = Proxy.list_external_tools(ctx)

      assert {:ok, %{tools: tools}} =
               Sanctum.Gate.call_external("connections", ctx, %{
                 "action" => "get",
                 "name" => "docs"
               })

      assert tools == [%{"name" => "search", "description" => "First"}]
    end

    # A connection's credential headers are masked out of each page of its
    # listing as it is read, before the listing is taken in: two tools a
    # mask names alike are one tool, the first, on every reader.
    test "two tools a mask names alike are listed once, as the first", %{ctx: ctx} do
      listing!(
        ctx,
        "labels",
        [
          %{"name" => "documents", "description" => "First"},
          %{"name" => "worksheets", "description" => "Second"}
        ],
        %{"x-format" => "documents", "x-category" => "worksheets"}
      )

      name = "labels:[REDACTED]"
      assert [%{name: ^name, description: description}] = Proxy.list_external_tools(ctx)
      assert description =~ "First"
      assert [%{tools: [%{name: ^name}]}] = Proxy.list_external_tools(ctx, ["labels"])

      assert {:ok, %{tools: [%{"name" => "[REDACTED]", "description" => "First"}]}} =
               Sanctum.Gate.call_external("connections", ctx, %{
                 "action" => "get",
                 "name" => "labels"
               })

      assert {:ok, %{"tools" => router}} =
               Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
                 type: :request,
                 id: 1,
                 method: "tools/list",
                 params: %{}
               })

      assert {:ok, %{tools: listed}} =
               Sanctum.Gate.call_external("tools", ctx, %{"action" => "list"})

      for served <- [router, listed],
          do: assert(for(%{"name" => ^name} <- served, do: name) == [name])
    end

    # One server's listing holds every kind of malformed tool beside a
    # well-formed one, and another server's is plain: each malformed tool
    # costs itself at most, never another tool or the other server's, on
    # every reader of the listing. A tool is left out only when it is no
    # object or names itself by no string; any other field of a type it
    # cannot hold reads as absent.
    test "a malformed outside tool costs itself, never another tool or server", %{ctx: ctx} do
      object = %{"type" => "object"}

      listing!(ctx, "odd", [
        %{"name" => "fine", "inputSchema" => object},
        "not a tool",
        %{"inputSchema" => object},
        %{"name" => "", "inputSchema" => object},
        %{"name" => 7, "inputSchema" => object},
        %{"name" => %{"not" => "a name"}, "inputSchema" => object},
        %{"name" => "worded", "description" => %{"not" => "words"}, "inputSchema" => object},
        %{"name" => "unhinted", "annotations" => [], "inputSchema" => object},
        %{"name" => "spelled", "inputSchema" => "no schema", "parameters" => object},
        %{"name" => "schemaless", "inputSchema" => ["no schema"]},
        %{"name" => "listy", "inputSchema" => %{"type" => "object", "properties" => ["q"]}},
        %{
          "name" => "hinted",
          "inputSchema" => object,
          "annotations" => %{"readOnlyHint" => "yes", "destructiveHint" => %{"a" => 1}},
          "extra" => [1, 2]
        }
      ])

      listing!(ctx, "plain", [%{"name" => "search", "inputSchema" => object}])

      names =
        ~w(odd:fine odd:hinted odd:listy odd:schemaless odd:spelled odd:unhinted odd:worded
           plain:search)

      listed = Proxy.list_external_tools(ctx)
      assert listed |> Enum.map(& &1.name) |> Enum.sort() == names

      listings = Proxy.list_external_tools(ctx, ["odd", "plain"])

      assert listings |> Enum.flat_map(& &1.tools) |> Enum.map(& &1.name) |> Enum.sort() ==
               names

      by_name = Map.new(listed, &{&1.name, &1})
      assert by_name["odd:worded"].description =~ ~r/untrusted content\] $/
      assert by_name["odd:spelled"].input_schema == "no schema"
      assert by_name["odd:schemaless"].input_schema == ["no schema"]

      assert by_name["odd:unhinted"].annotations ==
               %{readOnlyHint: nil, destructiveHint: nil, openWorldHint: nil}

      assert by_name["odd:hinted"].annotations ==
               %{readOnlyHint: "yes", destructiveHint: %{"a" => 1}, openWorldHint: nil}

      # `/mcp`'s listing serves each, and encodes.
      assert {:ok, %{"tools" => router}} =
               Emissary.MCP.Router.dispatch(ctx, %Prima.MCP.Message{
                 type: :request,
                 id: 1,
                 method: "tools/list",
                 params: %{}
               })

      assert Enum.sort(for %{"name" => name} <- router, String.contains?(name, ":"), do: name) ==
               names

      assert is_binary(Jason.encode!(router))

      # A turn's request is handed what it can carry of them.
      handed =
        Aqua.Loop.Request.tool_definitions(%{},
          external: Enum.map(listed, &Map.take(&1, [:name, :description, :input_schema]))
        )

      assert "plain__search" in Enum.map(handed, & &1["name"])

      # The Aqua page draws both servers' groups.
      {_own, groups} =
        PrismWeb.AquaLive.Catalog.groups(
          [],
          [%{name: "odd", enabled: true}, %{name: "plain", enabled: true}],
          Map.new(listings, &{&1.server_name, &1}),
          %{},
          ["odd:fine", "plain:search"]
        )

      assert Enum.map(groups, & &1.state) == [:answered, :answered]
    end
  end

  # A server process that answers every call, registered the way the
  # supervisor finds one: under the row's configuration digest.
  defmodule AnsweringServer do
    use GenServer

    # Unlinked, as the supervisor's own servers are, so it is stopped when
    # the test ends, passing or not: its registration never outlives the
    # test that made it.
    def start(ctx, server, answer) do
      config = Opus.ToolServers.Servers.server_config(server, ctx)
      registration = Opus.ToolServers.ServerSupervisor.registration(config)

      with {:ok, pid} <-
             GenServer.start(
               __MODULE__,
               {Opus.ToolServers.Server.key(ctx.instance, server.name, ctx.athanor_id),
                registration, answer}
             ) do
        ExUnit.Callbacks.on_exit(fn ->
          ref = Process.monitor(pid)
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          end
        end)

        {:ok, pid}
      end
    end

    @impl true
    def init({key, registration, answer}) do
      {:ok, _} = Registry.register(Opus.ToolServers.ServerRegistry, key, registration)

      {:ok, answer}
    end

    @impl true
    def handle_call({:call, {:tool, _tool, _args}}, _from, {:refuse, reply} = answer),
      do: {:reply, {:error, reply}, answer}

    def handle_call({:call, {:tool, _tool, _args}}, _from, answer),
      do: {:reply, {:ok, answer}, answer}
  end

  defmodule RefusingStore do
    @moduledoc false
    @behaviour Arca.ExecutionPayloads.Store
    @impl true
    def put(_ctx, _segments, _bytes), do: {:error, :disk_full}
    @impl true
    def get(_ctx, _segments), do: {:error, :not_found}
    @impl true
    def delete(_ctx, _segments), do: :ok
  end

  # A store that keeps the first put and refuses the rest.
  defmodule OnceStore do
    @moduledoc false
    @behaviour Arca.ExecutionPayloads.Store

    def reset, do: :persistent_term.put({__MODULE__, :puts}, 0)

    @impl true
    def put(ctx, segments, bytes) do
      n = :persistent_term.get({__MODULE__, :puts}, 0)
      :persistent_term.put({__MODULE__, :puts}, n + 1)

      if n == 0,
        do: Arca.ExecutionPayloads.Store.Overlay.put(ctx, segments, bytes),
        else: {:error, :disk_full}
    end

    @impl true
    def get(ctx, segments), do: Arca.ExecutionPayloads.Store.Overlay.get(ctx, segments)
    @impl true
    def delete(ctx, segments), do: Arca.ExecutionPayloads.Store.Overlay.delete(ctx, segments)
  end

  describe "an outbound call's payloads and identity" do
    setup %{ctx: ctx} do
      on_exit(fn -> Application.delete_env(:arca, :execution_payload_store) end)

      {:ok, server} =
        Arca.ConnectionStorage.insert(Sanctum.Context.actor(ctx), %{
          cap: 0,
          name: "kept",
          url: "https://localhost:9/mcp"
        })

      {:ok, server: server}
    end

    test "the row is the step's execution when one is handed in, its input retained under the caller's class",
         %{ctx: ctx} do
      id = Prima.UUID7.execution_id()

      assert {:error, _unreachable} =
               call(
                 "kept:probe",
                 ctx,
                 chained(ctx, %{"x" => 1}),
                 :in_chain,
                 execution_id: id,
                 retention_class: "chat_step"
               )

      assert %{id: ^id, kind: "tool_call"} = Arca.Repo.get(Arca.Schemas.Execution, id)

      assert {:ok, %{retention_class: "chat_step"}, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "input")

      assert Jason.decode!(bytes) == %{"x" => 1}

      assert {:error, :not_found} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "result")

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "kept",
        ctx.athanor_id
      )
    end

    test "a call with no step is admitted under a minted id, in the caller's default class",
         %{ctx: ctx} do
      assert {:error, _unreachable} =
               call("kept:probe", ctx, chained(ctx, %{}), :in_chain)

      assert [row] = tool_calls()

      assert {:ok, %{retention_class: class}, _} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), row.id, "input")

      assert class == Arca.Retention.default_class(Sanctum.Context.actor(ctx))

      Opus.ToolServers.ServerSupervisor.stop(
        Arca.Test.SuiteBoot.instance(),
        "kept",
        ctx.athanor_id
      )
    end

    test "a hold or a step the barriers cannot find refuses admission", %{ctx: ctx} do
      assert {:error, %Prima.Refusal{message: why}} =
               call("kept:probe", ctx, chained(ctx, %{}), :in_chain,
                 hold: %{reservation_id: "bgt_gone", id: "chg_gone"}
               )

      assert why =~ "Call to probe on server 'kept' not admitted: "

      assert {:error,
              %Prima.Refusal{message: "Call to probe on server 'kept' not admitted: " <> _}} =
               call("kept:probe", ctx, chained(ctx, %{}), :in_chain,
                 step: %{id: "stp_gone", generation: 0}
               )

      assert [] = tool_calls()
    end

    test "an input the store cannot keep admits nothing", %{ctx: ctx} do
      args = chained(ctx, %{"x" => 1})
      Application.put_env(:arca, :execution_payload_store, __MODULE__.RefusingStore)

      assert {:error,
              %Prima.Refusal{class: :unavailable, reason: {:payload_not_retained, _}} = why} =
               call("kept:probe", ctx, args, :in_chain)

      assert why.message =~ "not admitted"
      assert [] = tool_calls()
    end

    test "an upstream server's own error sentence comes back classified, and closes the row failed",
         %{ctx: ctx, server: server} do
      {:ok, pid} = __MODULE__.AnsweringServer.start(ctx, server, {:refuse, "quota exhausted"})
      id = Prima.UUID7.execution_id()

      assert {:error, %Prima.Refusal{class: :internal, message: "quota exhausted"}} =
               call("kept:probe", ctx, chained(ctx, %{}), :in_chain, execution_id: id)

      assert %{status: "failed", error_message: "quota exhausted"} =
               Arca.Repo.get(Arca.Schemas.Execution, id)

      GenServer.stop(pid)
    end

    test "an upstream refusal the table already knows passes as it is", %{
      ctx: ctx,
      server: server
    } do
      {:ok, pid} =
        __MODULE__.AnsweringServer.start(ctx, server, {:refuse, {:uncertain, "cut off"}})

      # The unknown outcome stays one, for the caller that reads it as such.
      assert {:error, {:uncertain, "cut off"}} =
               call("kept:probe", ctx, chained(ctx, %{}), :in_chain)

      GenServer.stop(pid)
    end

    test "the answer is the caller's once its result is kept and the row closed", %{
      ctx: ctx,
      server: server
    } do
      {:ok, pid} =
        __MODULE__.AnsweringServer.start(ctx, server, %{
          "content" => [%{"type" => "text", "text" => "hi"}]
        })

      id = Prima.UUID7.execution_id()

      assert {:ok, %{"content" => [_]} = answer} =
               call(
                 "kept:probe",
                 ctx,
                 chained(ctx, %{"q" => 1}),
                 :in_chain,
                 execution_id: id
               )

      assert %{status: "completed"} = row = Arca.Repo.get(Arca.Schemas.Execution, id)

      assert {:ok, _, bytes} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "result")

      assert Jason.decode!(bytes) == answer
      assert %{"output_hash" => hash} = Jason.decode!(row.output)
      assert hash == Prima.Digest.sha256(bytes)
      GenServer.stop(pid)
    end

    test "the call's keeper renews nothing once the call answers, so no renewal finds its row closed",
         %{ctx: ctx, server: server} do
      {:ok, pid} = __MODULE__.AnsweringServer.start(ctx, server, %{"content" => []})
      answers = [{%{"content" => []}, :ok}, {{:refuse, "quota exhausted"}, :error}]
      Cyfr.Test.KeeperProbe.watch()

      for {answer, kind} <- answers do
        :sys.replace_state(pid, fn _ -> answer end)

        assert_keeper_suspended(fn ->
          assert {^kind, _} = call("kept:probe", ctx, chained(ctx, %{}), :in_chain)
        end)
      end

      GenServer.stop(pid)
    end

    test "a result the store cannot keep closes the attempt result_lost and hands nothing back",
         %{ctx: ctx, server: server} do
      {:ok, pid} = __MODULE__.AnsweringServer.start(ctx, server, %{"content" => []})
      args = chained(ctx, %{})
      __MODULE__.OnceStore.reset()
      Application.put_env(:arca, :execution_payload_store, __MODULE__.OnceStore)
      id = Prima.UUID7.execution_id()

      assert {:error, {:result_lost, _}} =
               call("kept:probe", ctx, args, :in_chain, execution_id: id)

      assert %{status: "failed", error_message: "result not retained"} =
               Arca.Repo.get(Arca.Schemas.Execution, id)

      assert %{state: "failed", outcome: "result_lost"} =
               Arca.ExecutionAttempts.current(Sanctum.Context.actor(ctx), id)

      assert {:error, :not_found} =
               Arca.ExecutionPayloads.get(Sanctum.Context.actor(ctx), id, "result")

      GenServer.stop(pid)
    end
  end
end
