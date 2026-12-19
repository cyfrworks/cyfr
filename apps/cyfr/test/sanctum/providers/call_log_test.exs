# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Sanctum.Providers.CallLogTest do
  @moduledoc """
  The call log's tool (`Sanctum.Providers.CallLog`), handed the
  caller's actor alone: its declarations, its authorization, its outage
  refusal, and the correlation of a request's rows with its decisions.
  """

  use ExUnit.Case, async: false

  alias Sanctum.Context
  alias Sanctum.Providers.CallLog, as: MCP

  setup tags do
    Cyfr.Test.Sandbox.setup!(tags)
    {:ok, ctx: Sanctum.TestContext.local(:api)}
  end

  describe "tools/0" do
    test "declares the call log's tool under sanctum, handed the actor" do
      assert Enum.map(MCP.tools(), & &1.name) == ["call_log"]
      assert MCP.service() == "sanctum"
      assert Prima.Provider.context_kind(MCP) == :actor

      # The gate resolves the tool to this provider. A second declaration of
      # it on the roster refuses the catalog's boot (`:tool_registered_twice`).
      assert {:ok, {MCP, _meta}} = Sanctum.Catalog.lookup("call_log")
    end
  end

  describe "call_log tool schema" do
    test "only exposes read-only actions" do
      tools = MCP.tools()
      tool = Enum.find(tools, &(&1.name == "call_log"))
      actions = tool.input_schema["properties"]["action"]["enum"]
      assert actions == ["list", "get", "correlate", "stats"]

      for operation <- tool.operations do
        assert operation.kind == :read
        assert operation.planes == [:external]
        assert operation.permission == :storage_read
        assert is_nil(operation.scope)
      end

      refute "log_started" in actions
      refute "log_completed" in actions
      refute "log_failed" in actions
    end
  end

  describe "call_log rows" do
    test "a row answers the refusal's class, never a JSON-RPC code", %{ctx: ctx} do
      decision =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: Prima.UUID7.request_id(),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "storage",
          action: "get",
          inserted_at: DateTime.utc_now(),
          admission: :refused,
          refusal_class: :forbidden,
          reason: "Not allowed."
        )

      :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})

      assert {:ok, row} =
               MCP.handle("call_log", actor(ctx), %{"action" => "get", "id" => decision.call_id})

      assert row.refusal_class == "forbidden"
      assert row.error == "Not allowed."
      refute Map.has_key?(row, :error_code)
    end

    test "get finds a row by the id list answers for it, the id its schema describes", %{
      ctx: ctx
    } do
      decision =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: Prima.UUID7.request_id(),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "storage",
          action: "get",
          inserted_at: DateTime.utc_now(),
          admission: :refused,
          refusal_class: :forbidden,
          reason: "Not allowed."
        )

      :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})

      assert {:ok, %{logs: [listed]}} =
               MCP.handle("call_log", actor(ctx), %{
                 "action" => "list",
                 "request_id" => decision.request_id
               })

      assert {:ok, ^listed} =
               MCP.handle("call_log", actor(ctx), %{"action" => "get", "id" => listed.id})

      # The request id names the chain, not a row: a client that passes it
      # to get finds nothing, so the schema must not describe it so.
      assert {:error, {:not_found, "Call", _}} =
               MCP.handle("call_log", actor(ctx), %{
                 "action" => "get",
                 "id" => decision.request_id
               })

      [tool] = MCP.tools()
      get = Enum.find(tool.operations, &(&1.action == "get"))
      [%{name: "id", description: description}] = get.args
      assert description =~ "as list answers it"
      refute description =~ ~r/^Request ID/
    end
  end

  # A call's row goes with its retention (`Arca.Retention.CallLogs`) or an
  # update (`Sanctum.CallLog.retire/1`), and its decision stays. What is
  # left tells no cause, so what is said is true of both.
  describe "a call that is listed and whose detail is gone" do
    setup %{ctx: ctx} do
      old = opened(ctx, DateTime.add(DateTime.utc_now(), -45, :day))
      assert {:ok, 1} = Arca.Retention.CallLogs.prune(actor(ctx), 30, false)
      {:ok, old: old, words: Prima.Refusal.message(:call_not_kept)}
    end

    test "get says its detail is gone, and of an id nobody had that there is none", %{
      ctx: ctx,
      old: old,
      words: words
    } do
      get = fn ctx, id -> MCP.handle("call_log", actor(ctx), %{"action" => "get", "id" => id}) end

      assert {:error, reason} = get.(ctx, old.call_id)
      assert %{class: :not_found, message: ^words} = Sanctum.Refusals.classify(reason)
      # The number is the retention's own.
      assert words =~ "for #{Arca.Retention.CallLogs.default()} days unless"

      assert {:error, {:not_found, "Call", "call_none"}} = get.(ctx, "call_none")
      # Another athanor's call is not there.
      theirs = %{ctx | athanor_id: "ath_elsewhere"}
      assert {:error, {:not_found, "Call", _id}} = get.(theirs, old.call_id)
    end

    test "both correlates name it beside the decision that stands, and no call whose detail is kept",
         %{ctx: ctx, old: old, words: words} do
      kept = opened(%{ctx | request_id: old.request_id}, DateTime.utc_now())

      for {provider, tool} <- [{MCP, "call_log"}, {Sanctum.Providers.Decision, "decision"}] do
        correlate = fn id ->
          provider.handle(tool, actor(ctx), %{"action" => "correlate", "request_id" => id})
        end

        assert {:ok, %{decisions: [_, _], call_logs: [row], not_kept: gone}} =
                 correlate.(old.request_id)

        assert row.id == kept.call_id
        assert gone == [%{call_id: old.call_id, why: words}]
      end
    end

    test "list says where the log begins, whatever its filters and its size", %{ctx: ctx} do
      list = fn args ->
        {:ok, answer} = MCP.handle("call_log", actor(ctx), Map.put(args, "action", "list"))
        {length(answer.logs), answer.begins_at}
      end

      assert list.(%{}) == {0, nil}

      first = opened(ctx, DateTime.add(DateTime.utc_now(), -2, :day))
      _later = opened(ctx, DateTime.utc_now())
      begins = DateTime.to_iso8601(first.inserted_at)

      assert list.(%{}) == {2, begins}
      assert list.(%{"limit" => 1}) == {1, begins}
      assert list.(%{"request_id" => Prima.UUID7.request_id()}) == {0, begins}
    end

    # Retention runs beside a list: it takes the old row as the rows have
    # been read, and the beginning answered is still theirs.
    test "list's rows and its beginning are one view of the log", %{ctx: ctx} do
      old = opened(ctx, DateTime.add(DateTime.utc_now(), -45, :day))
      fresh = opened(ctx, DateTime.utc_now())
      marker = make_ref()
      on_exit(fn -> :telemetry.detach(marker) end)

      :ok =
        :telemetry.attach(
          marker,
          [:arca, :repo, :query],
          &__MODULE__.prune_once_listed/4,
          {self(), actor(ctx)}
        )

      assert {:ok, %{logs: rows, begins_at: begins}} =
               MCP.handle("call_log", actor(ctx), %{"action" => "list"})

      assert_received {:pruned, {:ok, 1}}
      assert Enum.map(rows, & &1.id) == [fresh.call_id, old.call_id]
      assert begins == DateTime.to_iso8601(old.inserted_at)
    end

    def prune_once_listed(_event, _measured, %{query: "SELECT" <> query}, {pid, actor})
        when pid == self() do
      if query =~ "call_logs" and query =~ "ORDER BY",
        do: send(pid, {:pruned, Arca.Retention.CallLogs.prune(actor, 30, false)})
    end

    def prune_once_listed(_event, _measured, _query, _config), do: :ok

    defp opened(ctx, at) do
      decision =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: ctx.request_id || Prima.UUID7.request_id(),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "schedule",
          action: "create",
          inserted_at: at,
          admission: :admitted
        )

      :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{}})
      decision
    end
  end

  describe "write/delete verbs are unknown at dispatch" do
    test "the log is kernel-written and append-only: no write or delete verb is on the surface",
         %{ctx: ctx} do
      # Undeclared actions must be refused before handler dispatch.
      undeclared = [
        {"call_log", "log_started"},
        {"call_log", "log_completed"},
        {"call_log", "log_failed"},
        {"call_log", "delete"}
      ]

      for {tool, verb} <- undeclared do
        {:error, %Prima.Refusal{stage: :admission, reason: {:unknown_action, name_action}}} =
          Sanctum.Gate.call_external(tool, ctx, %{"action" => verb})

        assert name_action == "#{tool}.#{verb}"
      end
    end
  end

  describe "correlate authorization" do
    setup do
      no_read_ctx = %Context{
        instance: instance(),
        via: :mcp,
        user_id: "regular_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, no_read_ctx: no_read_ctx}
    end

    test "call_log.correlate requires :storage_read like its siblings", %{no_read_ctx: ctx} do
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :storage_read}}} =
               Sanctum.Gate.call_external("call_log", ctx, %{
                 "action" => "correlate",
                 "request_id" => "req_x"
               })
    end

    # A row's call id passed where a request id belongs matches nothing,
    # and the answer says so rather than four empty lists.
    test "correlate of an id nothing carries says it matched nothing", %{ctx: ctx} do
      assert {:error, reason} =
               MCP.handle("call_log", actor(ctx), %{
                 "action" => "correlate",
                 "request_id" => "call_none"
               })

      assert err_msg(reason) == "Request not found: call_none"
    end
  end

  describe "call_log.stats authorization" do
    setup do
      no_read_ctx = %Context{
        instance: instance(),
        via: :mcp,
        user_id: "regular_user",
        athanor_id: "ath_test",
        permissions: MapSet.new([:execute]),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      {:ok, no_read_ctx: no_read_ctx}
    end

    test "stats requires :storage_read like its siblings", %{no_read_ctx: ctx} do
      assert {:error,
              %Prima.Refusal{stage: :admission, reason: {:missing_permission, :storage_read}}} =
               Sanctum.Gate.call_external("call_log", ctx, %{"action" => "stats"})
    end

    test "stats succeeds for a :storage_read context", %{ctx: ctx} do
      assert {:ok, result} = MCP.handle("call_log", actor(ctx), %{"action" => "stats"})
      assert is_integer(result.total)
      assert is_integer(result.errors)
    end
  end

  # Walks every action each tool declares in its input schema and asserts the
  # handler denies an unprivileged context. Pins authorization on all current
  # actions and fails when a future action ships without an authorize call
  # (an unauthorized probe must never fall through to a data-bearing path).
  # Each success is held to the entry its action declares
  # (`Prima.Operation`'s `answers`), required fields and all.
  describe "what each action answers" do
    test "the answers of call_log's actions name no other action" do
      [tool] = MCP.tools()
      assert tool.output_schema
      assert_views_name_no_other_action(tool)
    end

    test "each success is its declared entry", %{ctx: ctx} do
      decision =
        Prima.Decision.new(
          call_id: Prima.UUID7.generate_id("call"),
          request_id: Prima.UUID7.request_id(),
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          plane: :external,
          tool: "storage",
          action: "get",
          inserted_at: DateTime.utc_now(),
          admission: :admitted
        )

      :ok = Sanctum.Decisions.open(ctx, decision, %{input: %{"path" => "data/x"}})
      held = &Prima.Test.Answers.assert_answer(MCP, "call_log", &1, &2, &3)

      call = fn action, args ->
        MCP.handle("call_log", actor(ctx), Map.put(args, "action", action))
      end

      assert %{logs: [_]} =
               held.("list", "logs", call.("list", %{"request_id" => decision.request_id}))

      held.("get", "call", call.("get", %{"id" => decision.call_id}))

      assert %{call_logs: [_], decisions: [_]} =
               held.(
                 "correlate",
                 "correlation",
                 call.("correlate", %{"request_id" => decision.request_id})
               )

      assert %{total: total} = held.("stats", "stats", call.("stats", %{}))
      assert total >= 1
    end

    # A row's door, status and refusal class are each one of their
    # vocabulary's values (`Prima.Via`, `Arca.CallLog`, `Prima.Refusal`).
    test "a row's via, status and refusal class are declared with their vocabularies" do
      [tool] = MCP.tools()
      get = Enum.find(tool.operations, &(&1.action == "get"))
      row = Prima.Operation.example_answer(get, "call", :full)

      for field <- [:via, :status, :refusal_class] do
        refute Prima.Operation.answer_error(get, "call", %{row | field => "__unknown__"}) == nil,
               "#{field}"
      end
    end
  end

  describe "declared tool actions all authorize" do
    test "every declared action denies a context without permissions" do
      no_perm_ctx = %Context{
        instance: instance(),
        via: :mcp,
        user_id: "no_perm_user",
        athanor_id: "ath_test",
        permissions: MapSet.new(),
        scope: :athanor,
        auth_method: :api_key,
        authenticated: true
      }

      # Minimal args per action so the call reaches the authorize path
      # instead of the missing-required-argument clause. A new action with
      # required args must be added here — the "Unauthorized" assert below
      # fails on the missing-arg error otherwise, forcing the pin.
      extra_args = fn
        {_, "get"} -> %{"id" => "guard_probe"}
        {_, "correlate"} -> %{"request_id" => "guard_probe"}
        _ -> %{}
      end

      for tool <- MCP.tools(),
          action <- tool.input_schema["properties"]["action"]["enum"] do
        args = Map.put(extra_args.({tool.name, action}), "action", action)

        case Sanctum.Gate.call_external(tool.name, no_perm_ctx, args) do
          {:error, %Prima.Refusal{stage: :admission, reason: reason}} ->
            assert Sanctum.Unauthorized.reason?(reason),
                   "#{tool.name}.#{action} error is not a permission denial: #{inspect(reason)}"

          {:error, reason} ->
            assert Sanctum.Unauthorized.reason?(reason),
                   "#{tool.name}.#{action} error is not a permission denial: #{inspect(reason)}"

          other ->
            flunk(
              "#{tool.name}.#{action} succeeded for an unprivileged context: #{inspect(other)}"
            )
        end
      end
    end
  end

  describe "a storage outage is a refusal, never a crash" do
    # Dropping the table inside the sandbox transaction is the outage: it
    # rolls back with the test.
    test "call_log.get", %{ctx: ctx} do
      Arca.Repo.query!("DROP TABLE call_logs")

      assert {:error, reason} =
               MCP.handle("call_log", actor(ctx), %{"action" => "get", "id" => "req_x"})

      assert err_msg(reason) =~ "unavailable"
    end
  end

  describe "a leg that cannot be read" do
    # A known request whose one matching store fails is never answered as
    # missing: the lookup says it could not be completed, and which record
    # it could not read. The rename rolls back with the sandbox.
    test "fails the lookup by the record it could not read, never as not found", %{ctx: ctx} do
      request_id = Prima.UUID7.request_id()
      append!(ctx, request_id: request_id)
      args = %{"action" => "correlate", "request_id" => request_id}

      assert {:ok, %{decisions: [_]}} = MCP.handle("call_log", actor(ctx), args)

      Arca.Repo.query!("ALTER TABLE decision_logs RENAME TO temporarily_unreadable")

      assert {:error, {:unavailable, _} = reason} = MCP.handle("call_log", actor(ctx), args)

      assert err_msg(reason) ==
               "The lookup of #{request_id} could not be completed, since the decision log " <>
                 "could not be read; storage is unavailable — retry shortly"
    end
  end

  describe "the decisions leg" do
    setup %{ctx: ctx} do
      other =
        Sanctum.Context.build(
          instance: instance(),
          user_id: "user_other_decision",
          athanor_id: "ath_other_decision",
          permissions: [:*],
          scope: :athanor,
          auth_method: :session,
          authenticated: true,
          via: :screen
        )

      request_id = Prima.UUID7.request_id()
      admitted = append!(ctx, request_id: request_id)

      refused =
        append!(ctx, request_id: request_id, admission: :refused, refusal_class: :forbidden)

      foreign = append!(other, request_id: request_id)

      host =
        append!(nil, request_id: request_id, admission: :refused, refusal_class: :unauthenticated)

      {:ok,
       other: other,
       request_id: request_id,
       admitted: admitted,
       refused: refused,
       foreign: foreign,
       host: host}
    end

    test "call_log.correlate carries the decisions leg beside its own", %{
      ctx: ctx,
      request_id: request_id,
      admitted: admitted,
      refused: refused
    } do
      assert {:ok, result} =
               MCP.handle("call_log", actor(ctx), %{
                 "action" => "correlate",
                 "request_id" => request_id
               })

      assert ids(result.decisions) == Enum.sort([admitted.call_id, refused.call_id])

      assert Enum.sort(Map.keys(result) -- [:decisions]) == [
               :call_logs,
               :executions,
               :not_kept,
               :policy_logs,
               :request_id
             ]

      # These decisions were appended with no row: the caller's own are
      # named, never the other athanor's nor the host's.
      assert Enum.sort(Enum.map(result.not_kept, & &1.call_id)) ==
               Enum.sort([admitted.call_id, refused.call_id])
    end
  end

  defp actor(ctx), do: Sanctum.Context.actor(ctx)

  # A caller shown one action of the tool learns of no other from what it
  # answers: no word of an entry or a field names another action.
  defp assert_views_name_no_other_action(tool) do
    actions = Enum.map(tool.operations, & &1.action)

    for action <- actions do
      view = Prima.Operation.restrict(tool, [action])

      words =
        view.output_schema
        |> Jason.encode!()
        |> String.downcase()
        |> String.split(~r/[^a-z_]+/)

      assert Enum.filter(actions -- [action], &(&1 in words)) == [], action
    end
  end

  defp instance, do: Arca.Test.SuiteBoot.instance()

  # One decision appended under `ctx`'s actor, or under the bare CYFR for
  # the host's row, with `fields` over an admitted default.
  defp append!(ctx, fields) do
    decision =
      Prima.Decision.new(
        Keyword.merge(
          [
            call_id: Prima.UUID7.generate_id("call"),
            user_id: ctx && ctx.user_id,
            athanor_id: ctx && ctx.athanor_id,
            plane: :external,
            tool: "storage",
            action: "get",
            inserted_at: DateTime.utc_now(),
            admission: :admitted
          ],
          fields
        )
      )

    :ok = Arca.DecisionLog.append(if(ctx, do: actor(ctx), else: instance()), decision)
    decision
  end

  defp ids(rows), do: rows |> Enum.map(& &1["call_id"]) |> Enum.sort()

  # The provider answers typed reasons where the class is clear; the shared
  # renderer is the one spelling of every sentence, so assert through it.
  # Plain strings pass through unchanged.
  defp err_msg(reason) do
    Sanctum.Refusals.render(reason) ||
      flunk("unrenderable refusal: #{inspect(reason)}")
  end
end
