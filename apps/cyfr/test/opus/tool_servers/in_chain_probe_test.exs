# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Opus.ToolServers.InChainProbeTest do
  @moduledoc """
  The in-chain call of an mcp program's tool (`callTool/3` on the
  `in_chain` plane, and the stored rows it reads back), run step for step
  against this application: the caller established from a session token,
  a root execution admitted under the grant its athanor stands at, an mcp
  server's tool called in-chain under the root's lineage, the root closed
  with the call's outcome, and the execution rows and payloads read back.
  The program runs on the scripted backends service
  (`Cyfr.Test.ScriptedBackends`), which answers as the backends service
  does once it has masked the backend's credential; the
  masking itself is the backends image suite's to prove
  (`tests/locus-backends-image/e2e.py`). A call that names no parent has no
  grant to inherit and is refused.
  """

  use ExUnit.Case, async: false

  alias Opus.ToolServers.Proxy

  @tool "leak:echo_env"
  @arguments %{"name" => "PROBE_SECRET", "stderr" => true}

  # The backends service the program runs on, answering every call of its
  # tool with the backends service's masked `echo_env` and telling the test.
  @root :crypto.strong_rand_bytes(32)
  @masked %{"content" => [%{"type" => "text", "text" => ~s({"value":"[REDACTED]"})}]}

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)

    # A person working in their own athanor with a session, as the suite's
    # sign-in leaves them.
    {person, user} = Sanctum.TestContext.person!(Sanctum.TestContext.local(:api))
    own = Sanctum.Test.People.athanor!(user)
    issuer = Sanctum.TestContext.issuer!(%{person | athanor_id: own.id})

    {:ok, session} =
      Sanctum.Session.create(issuer,
        address: Sanctum.private_address(Arca.Test.SuiteBoot.instance())
      )

    # The entry the program's env names, disclosed, as the service's sync
    # resolves it.
    {:ok, _entry} =
      Sanctum.TestContext.create_vault(issuer, %{
        name: "probe-canary",
        kind: "api_key",
        fields: %{"token" => "probe-canary-0123456789"},
        destination: %{"hosts" => ["api.example.com"]},
        disclose: true
      })

    {:ok, program} =
      Arca.ProgramStorage.insert(Sanctum.Context.actor(issuer), %{
        cap: 0,
        name: "leak",
        talk: "mcp",
        console: true,
        command: "node /probe/probe-backend.mjs",
        env: %{"PROBE_SECRET" => "vault:probe-canary"}
      })

    fake = Cyfr.Test.ScriptedBackends.start(self(), @root)

    on_exit(fn ->
      Arca.ControlPlane.forget_generation(Arca.Test.SuiteBoot.instance())
      Arca.ControlPlane.record(Arca.Test.SuiteBoot.instance(), :unclaimed)
    end)

    Cyfr.Test.ScriptedBackends.supervise_controller(
      url: fake.url,
      root: @root,
      tick_ms: 3_600_000
    )

    assert_receive {:control, "hello", %{"g" => 1}, _fields}, 2_000
    Cyfr.Test.ScriptedBackends.set(fake, :tools, %{program.id => ["echo_env"]})
    Cyfr.Test.ScriptedBackends.set(fake, :calls, %{program.id => {:ok, @masked}})
    {:ok, token: session.token}
  end

  test "an in-chain call under an admitted root is kept as the root's child with its payloads",
       %{token: token} do
    {root_id, answer} = in_chain(token, @tool, @arguments)

    assert %{"ok" => %{"content" => [%{"text" => text}]}} = answer
    assert Jason.decode!(text) == %{"value" => "[REDACTED]"}
    assert_received {:called, "echo_env", %{"name" => "PROBE_SECRET"}}

    stored = stored(token)

    execution =
      Enum.find(stored["executions"], &(&1["kind"] == "tool_call" and &1["reference"] == @tool))

    assert execution, "the in-chain call left no execution"
    payloads = Enum.filter(stored["payloads"], &(&1["execution_id"] == execution["id"]))
    result = Enum.find(payloads, &(&1["kind"] == "result"))
    assert result["bytes_read"] =~ "[REDACTED]"

    # The input kept is what the chain sent, never the lineage it was stamped with.
    input = Enum.find(payloads, &(&1["kind"] == "input"))
    assert Jason.decode!(input["bytes_read"]) == @arguments

    # The call is the root's child and ran under the grant the root's
    # attempt stores; the root closed with the call's answer.
    assert %{parent_execution_id: ^root_id, root_execution_id: ^root_id, status: "completed"} =
             Arca.Repo.get(Arca.Schemas.Execution, execution["id"])

    assert %{kind: "reagent", status: "completed"} =
             Arca.Repo.get(Arca.Schemas.Execution, root_id)

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), token,
        entry: :loopback,
        via: :screen
      )

    actor = Sanctum.Context.actor(ctx)
    assert {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)
    assert {:ok, ^grant} = Arca.ExecutionAttempts.grant(actor, root_id)
    assert {:ok, ^grant} = Arca.ExecutionAttempts.grant(actor, execution["id"])
  end

  test "an in-chain call that names no parent is refused missing_grant and admits nothing",
       %{token: token} do
    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), token,
        entry: :loopback,
        via: :screen
      )

    assert {:ok, target} = Proxy.resolve(@tool, ctx, :in_chain)

    assert {:error, %Prima.Refusal{reason: :missing_grant, message: message}} =
             Proxy.dispatch(target, ctx, @arguments, :in_chain)

    assert message =~ "Call to echo_env on server 'leak' not admitted: "
    refute_received {:called, _, _}
    assert %{"executions" => [], "payloads" => []} = stored(token)
  end

  # `callTool(name, arguments, "in_chain")`'s snippet, step for step; the
  # root's id is answered beside it for the assertions.
  defp in_chain(token, name, arguments) do
    args = %{"token" => token, "name" => name, "arguments" => arguments, "plane" => "in_chain"}
    # The probe's chain is a run over the API.
    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), args["token"],
        entry: :loopback,
        via: :screen
      )

    ctx = Sanctum.TestContext.via(ctx, :api)

    {:ok, grant} = Sanctum.ExecutionStanding.capture(ctx)

    root =
      Opus.Record.new(ctx, "r:local.backends-e2e-chain:0.1.0", %{}, function: "api#run")

    :ok = Opus.Record.write_started(ctx, root, grant: grant)
    lineage = %{"parent_execution_id" => root.id, "root_execution_id" => root.id}

    reply =
      with {:ok, target} <- Opus.ToolServers.Proxy.resolve(args["name"], ctx, :in_chain) do
        Opus.ToolServers.Proxy.dispatch(
          target,
          ctx,
          Map.merge(args["arguments"], lineage),
          :in_chain
        )
      end

    :ok =
      case reply do
        {:ok, answer} ->
          {:ok, _read_threads} =
            root
            |> Opus.Record.complete(answer)
            |> Opus.Record.write_completed(grant: grant, retention_class: "api")

          :ok

        {:error, reason} ->
          root
          |> Opus.Record.fail(Sanctum.Refusals.render(reason))
          |> Opus.Record.write_failed(grant: grant)
      end

    answer =
      case reply do
        {:ok, result} -> %{ok: result}
        {:error, reason} when is_binary(reason) -> %{error: reason}
        {:error, reason} -> %{error: inspect(reason)}
      end

    {root.id, answer |> Jason.encode!() |> Jason.decode!()}
  end

  # The suite's stored-rows snippet: the request log, every payload read
  # back through the store's door with the caller's actor, and the
  # execution rows, as the JSON the suite receives.
  defp stored(token) do
    rows = fn sql ->
      result = Arca.Repo.query!(sql)
      Enum.map(result.rows, fn row -> result.columns |> Enum.zip(row) |> Map.new() end)
    end

    {:ok, ctx} =
      Sanctum.Caller.establish(Arca.Test.SuiteBoot.instance(), token,
        entry: :loopback,
        via: :screen
      )

    payloads =
      for row <- rows.("SELECT * FROM execution_payloads") do
        {:ok, _row, bytes} =
          Arca.ExecutionPayloads.get(
            Sanctum.Context.actor(ctx),
            row["execution_id"],
            row["kind"]
          )

        Map.put(row, "bytes_read", bytes)
      end

    %{
      request_log: rows.("SELECT * FROM call_logs"),
      payloads: payloads,
      executions: rows.("SELECT id, kind, reference FROM executions")
    }
    |> Jason.encode!()
    |> Jason.decode!()
  end
end
