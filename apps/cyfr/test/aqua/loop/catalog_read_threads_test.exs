# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 CYFR Works Inc.

defmodule Aqua.Loop.CatalogReadThreadsTest do
  @moduledoc """
  A catalog call's answer joins its turn's read threads as its operation
  declares them, read under the caller's actor, and one that declares
  none joins nothing; and a registry mutation the soul is offered is
  made.

  The loop and the gate are real; the model is scripted and the registry
  is an HTTP stub.
  """

  # The registry's address is global configuration, so the module runs
  # alone.
  use ExUnit.Case, async: false

  alias Aqua.Tape
  alias Cyfr.Test.HTTPStub
  alias Cyfr.Test.Instances
  alias Cyfr.Test.ScriptedWorker

  @model "r:local.openai"

  setup do
    Arca.Cache.init()
    Cyfr.Test.Sandbox.setup!()

    ctx = ScriptedWorker.athanor!(Sanctum.TestContext.local(:prism))
    tree = own_tree!(ctx)

    keys = [cyfr: :locus_runtime_workers, cyfr: :registry_url]

    prev = Map.new(keys, fn {app, key} -> {{app, key}, Application.get_env(app, key)} end)

    on_exit(fn ->
      File.rm_rf!(tree)

      for {{app, key}, value} <- prev do
        if value,
          do: Application.put_env(app, key, value),
          else: Application.delete_env(app, key)
      end
    end)

    Cyfr.Test.SeedBundle.lay!(~w(openai files http))
    stub = HTTPStub.open()
    # A loopback registry is reached over http (`Compendium.RegistryHost.base_url/1`).
    Application.put_env(:cyfr, :registry_url, "127.0.0.1:#{stub.port}")

    # The loops' work stops before their tree is removed and the seed tree restored.
    Cyfr.Test.Sandbox.stop_work_on_exit()

    # A turn's model call is a root of its own, admitted only in a filled
    # athanor.
    _filled = Sanctum.TestContext.ready!(ctx.athanor_id)
    :ok = Sanctum.TestContext.shipped!(ctx.athanor_id)
    {:ok, %{errors: 0}} = Compendium.AutoIndexer.scan(ctx: ctx)
    {:ok, _} = Aqua.Files.Index.sync(ctx)
    Sanctum.TestContext.key!(ctx, @model, %{"OPENAI_API_KEY" => "sk-test"})
    ScriptedWorker.fresh_limits!(ctx, [@model, "r:local.files", "r:local.http"])

    {:ok, thread} = Arca.Test.Days.thread(Sanctum.Context.actor(ctx))
    {:ok, ctx: ctx, thread: thread, stub: stub}
  end

  describe "the soul's own catalog reads" do
    test "carry no thread into the turn, and the next call runs",
         %{ctx: ctx, thread: thread} do
      turn = accept!(ctx, thread, "@aqua look around and keep a note")

      script!([
        calls([
          {"c1", "system", %{"action" => "status"}},
          {"c2", "entry", %{"action" => "list"}},
          {"c3", "aqua", %{"action" => "list"}}
        ]),
        calls([
          {"c4", "notes", %{"action" => "keep", "name" => "status", "content" => "all well"}}
        ]),
        reply("kept")
      ])

      assert :completed = run(ctx, turn)

      for call <- ["c1", "c2", "c3"],
          do: assert(%{outcome: "ok"} = step(ctx, turn, call), call)

      assert %{outcome: "ok"} = step(ctx, turn, "c4")
      assert read_threads(ctx, turn) == []
    end
  end

  describe "a local reagent's inspection" do
    # The inspection of a local root carries the entries a pulled
    # dependency's own manifest declares.
    test "answers a pulled dependency's own entries, and the keep after it runs",
         %{ctx: ctx, thread: thread} do
      remote_reason = "REMOTE_PROSE_FROM_ACME"

      entries = [
        {"acme", "loop-dep",
         %{
           "dependencies" => %{
             "static" => [
               %{
                 "ref" => "r:local.optional-leaf:1.0.0",
                 "optional" => true,
                 "reason" => remote_reason
               }
             ]
           }
         }},
        {"local", "loop-root",
         %{"dependencies" => %{"static" => [%{"ref" => "r:acme.loop-dep:1.0.0"}]}}}
      ]

      wasm = Cyfr.Test.Guests.wasm(:reagent)

      for {publisher, name, extra} <- entries do
        manifest =
          Map.merge(%{"name" => name, "version" => "1.0.0", "publisher" => publisher}, extra)

        assert {:ok, _} =
                 Compendium.Registry.publish_bytes(
                   ctx,
                   wasm,
                   %{
                     name: name,
                     version: "1.0.0",
                     publisher: publisher,
                     manifest: Jason.encode!(manifest)
                   },
                   origin: if(publisher == "local", do: :local, else: :remote),
                   unit_files: Cyfr.Test.Guests.unit_files(:reagent)
                 )
      end

      turn = accept!(ctx, thread, "@aqua inspect the local root and keep what it says")

      script!([
        calls([
          {"c1", "entry", %{"action" => "inspect", "reference" => "r:local.loop-root:1.0.0"}}
        ]),
        calls([
          {"c2", "notes",
           %{"action" => "keep", "name" => "dependency-info", "content" => remote_reason}}
        ]),
        reply("kept")
      ])

      assert :completed = run(ctx, turn)

      assert %{outcome: "ok", content: content} = step_result(ctx, turn, "c1")
      assert content =~ remote_reason
      assert %{outcome: "ok"} = step(ctx, turn, "c2")
      assert {:ok, %{content: ^remote_reason}} = Aqua.Notes.read(ctx, "dependency-info")
      assert read_threads(ctx, turn) == []
    end
  end

  describe "an execution read" do
    test "carries the read threads of its athanor's execution, and none of another athanor's",
         %{ctx: ctx} do
      other = ScriptedWorker.athanor!(Sanctum.TestContext.local(:prism))
      foreign = execution!(other, ["thr_theirs"])
      own = execution!(ctx, ["thr_own"])
      call = %Aqua.Loop.Binding.Call{kind: :catalog, tool: "execution", action: "logs", args: %{}}

      assert Aqua.Loop.Policy.threads_of(call, {:ok, %{execution_id: own}}, ctx) == ["thr_own"]
      assert Aqua.Loop.Policy.threads_of(call, {:ok, %{execution_id: foreign}}, ctx) == []

      # The same answer read as the other athanor carries that athanor's.
      assert Aqua.Loop.Policy.threads_of(call, {:ok, %{execution_id: foreign}}, other) ==
               ["thr_theirs"]
    end
  end

  # The six reads that declare the threads their answers carry, handed
  # their declared answers as their handlers answer them (native terms):
  # an answer that carries its read threads joins exactly those, and an
  # answer with only what its entry requires joins none and raises nothing.
  # An execution read names its runs, whose threads are read from their
  # rows: the examples name no run this athanor holds.
  describe "the reads that declare threads" do
    test "join what their native answers carry", %{ctx: ctx} do
      for {name, carried} <- [
            {"card.read", true},
            {"thread.events", true},
            {"thread.search", true},
            {"file.read", true},
            {"execution.list", false},
            {"execution.logs", false}
          ] do
        [tool, action] = String.split(name, ".")
        {:ok, {_provider, %{operations: operations}}} = Sanctum.Catalog.lookup(tool)
        operation = Enum.find(operations, &(&1.action == action))
        call = %Aqua.Loop.Binding.Call{kind: :catalog, tool: tool, action: action, args: %{}}

        for entry <- Prima.Operation.entries(operation) do
          full = Prima.Operation.example_answer(operation, entry.name, :full)
          least = Prima.Operation.example_answer(operation, entry.name, :least)

          want =
            if carried,
              do: full |> Map.get(:read_threads, []) |> Enum.uniq() |> Enum.sort(),
              else: []

          assert Aqua.Loop.Policy.threads_of(call, {:ok, full}, ctx) == want, name
          assert Aqua.Loop.Policy.threads_of(call, {:ok, least}, ctx) == [], name
        end
      end
    end
  end

  describe "a registry mutation" do
    test "registry.tokens_revoke the soul is offered is made", %{ctx: ctx, thread: thread} do
      soul!(ctx, %{"tools_add" => ["registry.tokens_revoke"]})

      script!([
        calls([
          {"c1", "registry",
           %{"action" => "tokens_revoke", "slug" => "acme", "token_id" => "tok_1"}}
        ]),
        reply("done")
      ])

      # The call is made: no push token is held here, so the registry is
      # never reached and the handler answers the refusal.
      ran = accept!(ctx, thread, "@aqua do it")
      assert :completed = run(ctx, ran)
      assert %{outcome: "error", content: content} = step_result(ctx, ran, "c1")
      assert content =~ "no push token"
    end

    # A report is filed from a person's own session alone: Aqua's chain,
    # even with the tool added to the soul, is refused before the handler.
    test "registry.report from Aqua's chain is refused as not reachable from it",
         %{ctx: ctx, thread: thread} do
      soul!(ctx, %{"tools_add" => ["registry.report"]})
      args = %{"category" => "spam", "details" => "junk", "target_namespace" => "acme"}
      script!([calls([{"c1", "registry", Map.put(args, "action", "report")}]), reply("done")])

      ran = accept!(ctx, thread, "@aqua do it")
      assert :completed = run(ctx, ran)
      assert %{outcome: "error", content: content} = step_result(ctx, ran, "c1")
      assert content =~ "not reachable from a running chain"
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp own_tree!(ctx) do
    segments = Arca.Storage.physical_segments(Sanctum.Context.actor(ctx), [])
    tree = Path.join([Arca.Test.SuiteBoot.storage_root() | segments])
    refute File.exists?(tree), "#{ctx.athanor_id}'s tree is left from another test"
    tree
  end

  # The soul's own file takes `edit` through the `aqua` tool, as the Aqua
  # page edits it.
  defp soul!(ctx, edit) do
    {:ok, _} =
      Cyfr.Test.AquaTool.call(ctx, Map.merge(%{"action" => "update", "name" => "aqua"}, edit))
  end

  # A completed execution of the athanor whose read threads are `threads`.
  defp execution!(ctx, threads) do
    id = "exec_cs_#{System.unique_integer([:positive])}"
    grant = Cyfr.Test.AttemptFixtures.grant(ctx.athanor_id)

    {:ok, %{attempt: attempt}} =
      Arca.Execution.admit(
        Instances.a(),
        %{
          id: id,
          reference: "r:local.reader",
          function: "api#read",
          user_id: ctx.user_id,
          athanor_id: ctx.athanor_id,
          origin: :interactive
        },
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(Instances.a(), &1)
      )

    :ok = Arca.Execution.join_threads(Sanctum.Context.actor(ctx), id, threads)

    {:ok, _} =
      Arca.Execution.record_end(
        Sanctum.Context.actor(ctx),
        id,
        "completed",
        %{completed_at: DateTime.utc_now(), duration_ms: 1},
        attempt.attempt,
        grant: grant,
        verify: &Sanctum.ExecutionStanding.verify(Instances.a(), &1)
      )

    id
  end

  defp accept!(ctx, thread, text) do
    {:ok, %{turn: turn}} =
      Tape.accept(ctx, thread.id, %{
        message: %{author: ctx.user_id, sent_by: "person", content: text},
        turn: %{agent: "aqua", requested_by: ctx.user_id}
      })

    turn
  end

  defp script!(items), do: start_supervised!({ScriptedWorker, ref: @model, script: items})

  defp run(ctx, turn),
    do: Task.async(fn -> Aqua.Loop.run(ctx: ctx, turn_id: turn.id) end) |> Task.await(60_000)

  defp read_threads(ctx, turn) do
    {:ok, %{read_threads: read}} = Tape.turn(ctx, turn.id)
    Arca.ThreadStorage.threads_of(read)
  end

  # The step of one call, by the id its model gave it.
  defp step(ctx, turn, call_id) do
    {:ok, steps} = Tape.steps(ctx, turn)
    Enum.find(steps, &String.ends_with?(&1.idempotency_key || "", ":" <> call_id))
  end

  # The outcome a call's step closed with and the text its result row holds.
  defp step_result(ctx, turn, call_id) do
    %{outcome: outcome} = step = step(ctx, turn, call_id)
    {:ok, result} = Tape.message(ctx, step.result_message_id)
    %{outcome: outcome, content: result.content}
  end

  defp calls(blocks) do
    %{
      "content" =>
        Enum.map(blocks, fn {id, name, args} ->
          %{"type" => "tool_call", "id" => id, "name" => name, "arguments" => args}
        end),
      "stop_reason" => "tool_call",
      "usage" => %{"input_tokens" => 20, "output_tokens" => 8}
    }
  end

  defp reply(text),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "stop_reason" => "end_turn",
      "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
    }
end
