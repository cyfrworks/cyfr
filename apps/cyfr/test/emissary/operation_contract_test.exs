# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Emissary.OperationContractTest do
  @moduledoc """
  One contract per operation, whoever calls it (ARCHITECTURE.md §1.2):
  every example of the operation contract's vector
  (`tests/fixtures/operation_contract.json`, which `mix ops.gen.cli` writes
  from the catalog) goes through every caller of the gate to the owner,
  here the mirror (`Cyfr.Test.OperationContractMirror`), which declares
  every operation's arguments under its own tool names. Each arrives with
  exactly the arguments the cast passed, or is refused with the cast's
  class and sentence, and the gate's decision and call rows record it
  alike, under the caller's door.

  A caller is every production module that calls
  `Sanctum.Gate.call_external/4` or `call_in_chain/5`, read from the
  compiled modules, never from a list: one with no driver here fails the
  check the day it is written. The differences a plane states are the
  vector's data: a chain's host stamps its own lineage over the keys it
  owns, and a turn refuses a value the canonical form has none for before
  the gate.
  """

  use Emissary.Web.ConnCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Cyfr.Test.OperationContractMirror, as: Mirror
  alias Prima.Authority
  alias Prima.Authority.Blob
  alias Sanctum.Context

  @vector "tests/fixtures/operation_contract.json"

  # Each caller of the gate, by module, with the drivers that send an
  # example through it: `{door, plane, driver}`.
  @drivers %{
    PrismWeb.Ops => [{:screen, :external, :screen}, {:screen, :external, :request}],
    Aqua.Ops => [{:assistant, :external, :assistant}, {:turn, :in_chain, :turn}],
    Opus.Host.Children => [{:screen, :in_chain, :chain}],
    Emissary.MCP.Router => [{:mcp, :external, :wire}]
  }

  @gate [{Sanctum.Gate, :call_external}, {Sanctum.Gate, :call_in_chain}]

  setup do
    Prima.Test.RateLimiter.reset!()
    on_exit(fn -> Prima.Test.RateLimiter.reset!() end)
    :ok
  end

  test "every caller of the gate has a driver, and every driver a caller" do
    assert callers() == @drivers |> Map.keys() |> Enum.sort()
  end

  test "every example reaches the owner through every caller as the cast decided" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      failures =
        for {_module, drivers} <- @drivers,
            {door, plane, driver} <- drivers,
            operation <- vector["operations"],
            # A driver sends what its plane reaches, as the catalog declares
            # it: the mirror declares both planes for every action.
            Atom.to_string(plane) in operation["planes"],
            example <- operation["examples"],
            failure = check(fixture, {door, plane, driver}, operation, example),
            do: failure

      assert failures == [],
             failures
             |> Enum.group_by(&hd(String.split(&1, " ", parts: 2)))
             |> Enum.map_join("\n", fn {driver, failed} ->
               "#{driver}: #{length(failed)} failed\n  " <>
                 Enum.join(Enum.take(failed, 5), "\n  ")
             end)
    end)
  end

  test "a driver that adds a default fails the check" do
    vector = vector!()
    :ok = Mirror.start()

    Sanctum.Catalog.with_providers([Mirror, Mirror.Asked], fn ->
      fixture = fixture!()

      operation =
        Enum.find(vector["operations"], &(&1["tool"] == "entry" and &1["action"] == "search"))

      example = hd(operation["examples"])
      planted = fn tool, args -> drive(fixture, :screen, tool, Map.put(args, "limit", 20)) end

      assert check(fixture, {:screen, :external, planted}, operation, example) =~ "limit"
    end)
  end

  # ---------------------------------------------------------------------------
  # One example through one driver
  # ---------------------------------------------------------------------------

  # nil when the example arrived as the vector says, or the failure.
  defp check(fixture, {door, plane, driver}, operation, example) do
    tool = Mirror.tool(operation["tool"])
    action = operation["action"]
    args = example["args"]

    answer =
      if is_function(driver, 2),
        do: driver.(tool, Map.put(args, "action", action)),
        else: drive(fixture, driver, tool, Map.put(args, "action", action))

    got = %{answer: answer, received: Mirror.received(), receipt: receipt(tool)}

    want =
      expected(
        fixture,
        {door, plane, driver},
        action,
        Map.put(example, "tool", operation["tool"])
      )

    case compare(want, got) do
      :ok ->
        nil

      {:error, why} ->
        "#{inspect(driver)} #{operation["tool"]}.#{action} #{example["name"]}: #{why}"
    end
  end

  # What the example must do through this driver: the vector's verdict,
  # and where the plane states one, its difference.
  defp expected(fixture, {door, plane, driver}, action, example) do
    outcome = (plane == :in_chain && example["in_chain"]) || example["outcome"]

    preview =
      (driver == :request and outcome["passed"]) && unpreviewable(fixture, action, example)

    cond do
      driver == :turn and example["canonical"] == false ->
        {:before_gate, "invalid_argument"}

      refused = outcome["refused"] ->
        stage = if driver == :request, do: :before_gate, else: :gate
        {:refused, stage, refused["class"], refused["message"], door, plane}

      preview ->
        {:refused, :before_gate, elem(preview, 0), elem(preview, 1), door, plane}

      true ->
        # The gate stamps the chain's lineage before the call is logged.
        stamps = Map.get(fixture.stamps, driver, %{})

        given = example["logged"] || example["args"]

        given =
          if plane == :in_chain, do: Map.drop(given, Prima.Operation.host_stamped()), else: given

        logged = Map.merge(Map.put(given, "action", action), stamps)

        arrived = Map.merge(Map.put(outcome["passed"], "action", action), stamps)
        {:passed, arrived, logged, door, plane}
    end
  end

  defp compare({:before_gate, class}, %{answer: answer, received: received, receipt: receipt}) do
    cond do
      refusal(answer) == nil -> {:error, "was answered #{inspect(answer)}, not refused"}
      elem(refusal(answer), 0) != class -> {:error, "was refused #{inspect(refusal(answer))}"}
      received != [] -> {:error, "reached the owner: #{inspect(received)}"}
      receipt != [] -> {:error, "the gate recorded #{inspect(receipt)}"}
      true -> :ok
    end
  end

  defp compare({:refused, stage, class, message, door, plane}, got) do
    cond do
      refusal(got.answer) not in [{class, message}, {{:code, code(class)}, message}] ->
        {:error, "was answered #{inspect(got.answer)}, not refused #{class}: #{message}"}

      got.received != [] ->
        {:error, "reached the owner: #{inspect(got.received)}"}

      stage == :before_gate and got.receipt != [] ->
        {:error, "the gate recorded #{inspect(got.receipt)}"}

      stage == :gate and got.receipt != [{"refused", class, plane_name(plane), door_name(door)}] ->
        {:error, "the gate recorded #{inspect(got.receipt)}"}

      true ->
        :ok
    end
  end

  defp compare({:passed, arrived, logged, door, plane}, got) do
    cond do
      refusal(got.answer) != nil ->
        {:error, "was refused #{inspect(got.answer)}"}

      got.received != [{elem(hd(got.received ++ [{nil, nil}]), 0), arrived}] ->
        {:error, "the owner received #{inspect(got.received)}, not #{inspect(arrived)}"}

      got.receipt != [{"admitted", nil, plane_name(plane), door_name(door), logged}] ->
        {:error, "the gate recorded #{inspect(got.receipt)}, not #{inspect(logged)}"}

      true ->
        :ok
    end
  end

  # A request's preview is the confirmation's owner's
  # (`Sanctum.Consent.request_preview/4`): what it cannot show the person
  # is refused before the person is asked, whatever the cast passed.
  defp unpreviewable(fixture, action, example) do
    operation = Mirror.Asked.tool(example["tool"]) <> "." <> action

    case Sanctum.Consent.request_preview(
           fixture.ctx,
           operation,
           example["outcome"]["passed"],
           nil
         ) do
      {:ok, _preview} -> nil
      {:error, reason} -> refusal({:error, reason})
    end
  end

  # The class and sentence of a refusal, nil for an answer.
  defp refusal({:ok, _}), do: nil
  defp refusal({:refused, {:code, code}, message}), do: {{:code, code}, message}
  defp refusal({:refused, class, message}), do: {class, message}

  defp refusal({:error, reason}) do
    refusal = Sanctum.Refusals.classify(reason)
    {Atom.to_string(refusal.class), refusal.message}
  end

  # The JSON-RPC code the wire answers a refusal of `class` with.
  defp code(class),
    do:
      class
      |> String.to_existing_atom()
      |> Prima.MCP.Message.class_code(:tools_call)
      |> Prima.MCP.Message.error_code()

  defp plane_name(:in_chain), do: "in_chain"
  defp plane_name(:external), do: "external"
  defp door_name(door), do: Atom.to_string(door)

  # What the gate recorded of the calls to `tool` since the last read, as
  # `{admission, class, plane, door}` for a refusal and with the logged
  # arguments for an admission; the rows are taken away.
  defp receipt(tool) do
    decisions = Arca.Repo.all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))
    calls = Arca.Repo.all(from(c in Arca.Schemas.CallLog, where: c.tool == ^tool))
    Arca.Repo.delete_all(from(d in Arca.Schemas.DecisionLog, where: d.tool == ^tool))
    Arca.Repo.delete_all(from(c in Arca.Schemas.CallLog, where: c.tool == ^tool))
    vias = Map.new(calls, &{&1.request_id, &1})

    for decision <- decisions do
      call = Map.get(vias, decision.request_id, %{via: nil, input: nil})

      case decision.admission do
        "admitted" ->
          {"admitted", nil, decision.plane, call.via, call.input && Jason.decode!(call.input)}

        admission ->
          {admission, decision.refusal_class, decision.plane, call.via}
      end
    end
  end

  # ---------------------------------------------------------------------------
  # The drivers
  # ---------------------------------------------------------------------------

  # The console's call (`PrismWeb.Ops.call_tool/4`).
  defp drive(fixture, :screen, tool, args), do: PrismWeb.Ops.call_tool(fixture.ctx, tool, args)

  # A tincture's request: CYFR reads the asked act and its preview
  # (`Compendium.desktop_request/3`), and the card the person approves
  # calls what it read through the console's call. Confirmation is the
  # mirror's to simplify: the asked act is declared confirmed, the card's
  # call is the plain mirror's.
  defp drive(fixture, :request, "mirror_" <> catalog_tool = tool, args) do
    {action, args} = Map.pop!(args, "action")
    asked = Mirror.Asked.tool(catalog_tool) <> "." <> action

    case Compendium.desktop_request(fixture.ctx, asked, args) do
      {:ok, {:asks, ask}} ->
        PrismWeb.Ops.call_tool(fixture.ctx, tool, Map.put(ask.args, "action", action))

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Aqua's own call (`Aqua.Ops.call_tool/3`).
  defp drive(fixture, :assistant, tool, args), do: Aqua.Ops.call_tool(tool, fixture.ctx, args)

  # A turn's model call: read as the loop reads one (`Aqua.Loop.Binding`),
  # then dispatched in-chain under the turn's lineage.
  defp drive(fixture, :turn, tool, args) do
    {action, args} = Map.pop!(args, "action")

    with {:ok, call} <- Aqua.Loop.Binding.resolve(tool <> "." <> action, args) do
      Aqua.Loop.Binding.dispatch(call, %{
        ctx: fixture.guest,
        authority: fixture.authority,
        turn: fixture.turn,
        step: %{id: "step_contract", generation: 0}
      })
    end
  end

  # A running chain's call, as its host makes it (`Opus.Host.Children`):
  # the in-chain entry under the chain's authority and the lineage the host
  # reads off the calling execution. This is the one place the check calls
  # `Sanctum.Gate.call_in_chain/5`.
  defp drive(fixture, :chain, tool, args) do
    Sanctum.Gate.call_in_chain(tool, fixture.guest, args, fixture.authority,
      lineage: fixture.chain_lineage
    )
  end

  # The wire: a `tools/call` to `/mcp`, from an address of its own so the
  # transport's rate limit counts no other call.
  defp drive(fixture, :wire, tool, args) do
    body = %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{"name" => tool, "arguments" => args}
    }

    response =
      build_conn()
      |> Map.put(:remote_ip, client_address())
      |> put_req_header("authorization", "Bearer " <> fixture.token)
      |> mcp_post(body)
      |> Map.fetch!(:resp_body)
      |> Jason.decode!()

    case response do
      %{"result" => %{"isError" => true, "content" => [%{"text" => text}], "_meta" => meta}} ->
        {:refused, meta[Prima.MCP.Protocol.meta_refusal_class_key()], text}

      %{"result" => _result} ->
        {:ok, response}

      %{"error" => %{"message" => message} = error} ->
        # An admission refusal is answered as a JSON-RPC error by its class.
        {:refused, {:code, error["code"]}, message}
    end
  end

  # ---------------------------------------------------------------------------
  # Fixtures
  # ---------------------------------------------------------------------------

  defp vector! do
    [File.cwd!(), "..", "..", @vector] |> Path.join() |> File.read!() |> Jason.decode!()
  end

  # The person who owns the test athanor, signed in: their context as the
  # console holds it, the bearer the wire carries, and a running turn of
  # their Aqua and a running chain, each under an authority that grants
  # every mirrored action.
  defp fixture! do
    person = Sanctum.TestContext.owner!()
    instance = Arca.Test.SuiteBoot.instance()

    {:ok, %{token: token}} =
      Sanctum.TestContext.create_session(
        Context.build(
          instance: instance,
          user_id: person.id,
          provider: "local",
          athanor_id: Sanctum.TestContext.athanor_id(),
          permissions: Context.person_permissions(),
          auth_method: :session,
          via: :screen
        )
      )

    {:ok, ctx} = Sanctum.Caller.establish(instance, token, entry: :loopback, via: :screen)
    ctx = %{ctx | origin: :interactive}
    guest = Context.enter_guest(ctx)
    authority = granting()

    chain_lineage =
      ctx
      |> Cyfr.Test.AttemptFixtures.lineage!(%{authority: authority})
      |> Map.take([:parent_execution_id, :root_execution_id, :attempt])

    turn = turn!(ctx)

    %{
      ctx: ctx,
      guest: guest,
      token: token,
      authority: authority,
      turn: turn,
      chain_lineage: chain_lineage,
      stamps: %{
        chain: Map.new(chain_lineage, fn {key, value} -> {Atom.to_string(key), value} end),
        turn: %{
          "turn_id" => turn.id,
          "fence" => turn.fence,
          "step_id" => "step_contract",
          "thread_id" => turn.thread_id
        }
      }
    }
  end

  # A running turn of the person's Aqua in a thread of their own.
  defp turn!(ctx) do
    {:ok, own} = Arca.Test.Days.thread(Context.actor(ctx))

    {:ok, %{turn: turn}} =
      Aqua.Tape.accept(ctx, own.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: "@aqua the contract"},
        turn: %{
          agent: "aqua",
          requested_by: ctx.user_id,
          origin: :interactive,
          options: %{"agent" => "aqua"}
        }
      })

    {:ok, turn} =
      Aqua.Tape.start_turn(ctx, turn, %{
        grant: Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id),
        recovery_limit: Aqua.Runner.RecoveryPolicy.max_attempts()
      })

    turn
  end

  # A root authority whose ingress edge grants every mirrored action.
  defp granting do
    node = "r:local.operation-contract"
    tools = for tool <- Mirror.tools(), op <- tool.operations, do: "#{op.tool}.#{op.action}"

    {:ok, blob} =
      Blob.parse(%{
        "canonical" => "jcs-1",
        "nodes" => %{
          node => %{
            "limits" => %{
              "timeout" => "1m",
              "max_memory_bytes" => 67_108_864,
              "max_request_size" => 1_048_576,
              "max_response_size" => 5_242_880,
              "rate_limit" => %{"requests" => 1_000_000, "window" => "1m"},
              "max_concurrent_tasks" => 10
            },
            "edges" => %{"@ingress" => %{"tools" => tools}}
          }
        }
      })

    {:ok, authority} =
      Authority.root(
        %{source_ref: node, activation: %{node => "sha256:operation-contract"}},
        blob,
        ceiling: Sanctum.Policy.Ceiling.platform_ceiling()
      )

    authority
  end

  # ---------------------------------------------------------------------------
  # The callers
  # ---------------------------------------------------------------------------

  # Every production module whose compiled code calls an admission entry.
  defp callers do
    for app <- [:cyfr, :sanctum, :arca, :prima],
        path <- Path.wildcard(Path.join(Application.app_dir(app, "ebin"), "Elixir.*.beam")),
        production?(path),
        Enum.any?(Prima.Test.Beams.reaches(String.to_charlist(path)), fn {m, f, _a} ->
          {m, f} in @gate
        end) do
      path
      |> Path.basename(".beam")
      |> String.replace_prefix("Elixir.", "")
      |> then(&Module.concat([&1]))
    end
    |> Enum.sort()
  end

  # A module compiled from a file under an application's lib/.
  defp production?(path) do
    case :beam_lib.chunks(String.to_charlist(path), [:compile_info]) do
      {:ok, {_module, [compile_info: info]}} ->
        source = info |> Keyword.get(:source, ~c"") |> to_string()
        String.contains?(source, "/lib/") and not String.contains?(source, "/test/")

      _ ->
        false
    end
  end
end
